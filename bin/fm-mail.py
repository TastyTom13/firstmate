#!/usr/bin/env python3
# fm-mail.py - the IMAP/SMTP engine behind bin/fm-mail.sh.
#
# A small mail client used by fm-mail.sh:
#   read                   List unseen INBOX mail as a compact digest, each
#                          entry keyed by its IMAP uid.
#   read --id <uid>        Print the full body of the message with that uid
#                          (seen or not). Uses the text/plain part, else the
#                          text/html part converted to text (tags stripped,
#                          links kept as text, entities decoded), followed by
#                          any attached forwarded message, bounded to
#                          FM_MAIL_BODY_MAX characters (default 20000) with a
#                          truncation marker. Prints routing and authentication
#                          headers and, only when FM_MAIL_SAVE_MEDIA=1,
#                          saves image/audio attachments under
#                          data/captures/mail-<uid>/ in this home.
#   send <to> <subj> <body | ->   Send one SMTP message; "-" reads stdin.
#   poll_list              Emit unseen mail as tab-separated rows for the bash
#                          poll, bounded to uids this home has not surfaced,
#                          plus a retry-set of previously unfetchable uids;
#                          persists the retry-scan position and cap-1 turn flag.
#   seen <cursor>          Print a cursor file (used by `status`).
#
# All configuration arrives through the environment, never through arguments,
# so credentials never appear in argv or logs. read/poll use BODY.PEEK so mail
# is never marked seen before firstmate answers it.
import imaplib
import os
import re
import socket
import ssl
import sys
import email
import email.policy
import smtplib
from email.header import decode_header, make_header
from email.message import EmailMessage
from email.utils import formatdate, getaddresses
from html.parser import HTMLParser

USER = os.environ['FM_MAIL_USER']
PW = os.environ['FM_MAIL_PASS']
IMH = os.environ['FM_IMAP_HOST']
IMP = int(os.environ['FM_IMAP_PORT'])
STH = os.environ['FM_SMTP_HOST']
STP = int(os.environ['FM_SMTP_PORT'])
CTX = ssl.create_default_context()


def mail_timeout():
    """Seconds for IMAP/SMTP sockets. Invalid or non-positive values become 20."""
    raw = os.environ.get('FM_MAIL_TIMEOUT', '20')
    try:
        value = float(raw)
    except (TypeError, ValueError):
        value = 20.0
    if value <= 0:
        value = 20.0
    return value


MAIL_TIMEOUT = mail_timeout()
socket.setdefaulttimeout(MAIL_TIMEOUT)

MAX_PREVIEW = 200
READ_LIMIT = 20
BODY_MAX_DEFAULT = 20000


def body_max():
    """Characters of a full body to print. Invalid or non-positive values
    become the default."""
    try:
        value = int(os.environ.get('FM_MAIL_BODY_MAX', ''))
    except ValueError:
        value = BODY_MAX_DEFAULT
    return value if value > 0 else BODY_MAX_DEFAULT


def dec(s):
    """Decode an RFC-2047 header to display text, tolerating malformed input."""
    if not s:
        return ''
    try:
        return str(make_header(decode_header(s)))
    except Exception:
        return str(s)


def clean(s):
    """Collapse tabs/newlines/CR in a header value to single spaces so a
    crafted Subject/From can never split the tab-separated poll row or inject
    a fake uid line for the bash layer; strip surrounding whitespace too."""
    return re.sub(r'[\t\r\n]+', ' ', s or '').strip()


def connect_mailbox():
    m = imaplib.IMAP4_SSL(IMH, IMP, ssl_context=CTX, timeout=MAIL_TIMEOUT)
    m.login(USER, PW)
    return m


def body_preview(msg):
    """First non-empty text/plain line, else first non-empty text/html line,
    else empty. An empty plain-text alternative falls through to html so a
    valid message never loses its promised preview."""
    try:
        if msg is None:
            return ''
        for part in msg.walk():
            if part.get_content_type() == 'text/plain':
                text = (part.get_payload(decode=True) or b'').decode('utf-8', 'replace').strip()
                if text:
                    return text
        for part in msg.walk():
            if part.get_content_type() == 'text/html':
                raw = (part.get_payload(decode=True) or b'').decode('utf-8', 'replace')
                raw = re.sub(r'(?is)<(style|script)[^>]*>.*?</\1>', ' ', raw)
                preview = re.sub(r'<[^>]+>', ' ', raw)
                preview = ' '.join(preview.split())
                if preview:
                    return preview
    except Exception:
        return ''
    return ''


class HtmlText(HTMLParser):
    """Render an HTML body as readable text: drop head/style/script, break
    lines at block elements, bullet list items, and keep each link's target
    after its text."""
    BLOCK = {'p', 'div', 'br', 'tr', 'table', 'ul', 'ol', 'blockquote',
             'h1', 'h2', 'h3', 'h4', 'h5', 'h6', 'hr', 'pre'}
    SKIP = {'head', 'style', 'script', 'title'}

    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.out = []
        self.skip = 0
        self.links = []

    def handle_starttag(self, tag, attrs):
        if tag in self.SKIP:
            self.skip += 1
        elif tag == 'li':
            self.out.append('\n- ')
        elif tag in self.BLOCK:
            self.out.append('\n')
        elif tag in ('td', 'th'):
            self.out.append(' ')
        if tag == 'a':
            self.links.append((dict(attrs).get('href') or '', len(self.out)))

    def handle_endtag(self, tag):
        if tag in self.SKIP:
            self.skip = max(0, self.skip - 1)
        elif tag in self.BLOCK:
            self.out.append('\n')
        elif tag == 'a' and self.links:
            href, start = self.links.pop()
            text = ''.join(self.out[start:]).strip()
            if href and not href.startswith('#') and href not in text:
                self.out.append(' <%s>' % href.removeprefix('mailto:'))

    def handle_data(self, data):
        if not self.skip:
            self.out.append(data)

    def text(self):
        lines = [' '.join(line.split()) for line in ''.join(self.out).splitlines()]
        return re.sub(r'\n{3,}', '\n\n', '\n'.join(lines)).strip()


def html_to_text(raw):
    parser = HtmlText()
    parser.feed(raw)
    parser.close()
    return parser.text()


def part_text(part):
    """Decoded text of one text/* part; html is converted to plain text."""
    try:
        text = part.get_content()
    except Exception:
        text = (part.get_payload(decode=True) or b'').decode('utf-8', 'replace')
    if part.get_content_type() == 'text/html':
        return html_to_text(text)
    return text.strip()


def full_text(msg):
    """The readable body of a message: its text/plain part when non-empty,
    else its text/html part as text, then every attached forwarded message
    (message/rfc822) with its own headers, rendered the same way."""
    text = ''
    for pref in ('plain', 'html'):
        try:
            part = msg.get_body(preferencelist=(pref,))
        except Exception:
            part = None
        if part is not None:
            text = part_text(part)
            if text:
                break
    chunks = [text] if text else []
    try:
        attachments = list(msg.iter_attachments())
    except Exception:
        attachments = []
    for part in attachments:
        if part.get_content_type() != 'message/rfc822':
            continue
        try:
            inner = part.get_content()
        except Exception:
            continue
        chunks.append('\n'.join([
            '---------- Forwarded message ----------',
            'From: ' + clean(dec(inner.get('From'))),
            'Date: ' + clean(dec(inner.get('Date'))),
            'Subj: ' + clean(dec(inner.get('Subject'))),
            '',
            full_text(inner),
        ]))
    return '\n\n'.join(chunks).strip()


def printable(text):
    """Drop terminal control characters (escape sequences included) from
    mail text, keeping newlines and tabs."""
    return re.sub(r'[\x00-\x08\x0b-\x1f\x7f-\x9f]', '', text.replace('\r\n', '\n'))


def capture_dir(uid):
    """Private directory shared by one raw capture and its media."""
    home = os.environ.get('FM_HOME') or os.path.dirname(os.path.dirname(__file__))
    path = os.path.join(home, 'data', 'captures', 'mail-' + uid)
    if os.path.lexists(path) and (os.path.islink(path) or not os.path.isdir(path)):
        raise OSError('unsafe capture attachment directory: ' + path)
    os.makedirs(path, mode=0o700, exist_ok=True)
    if os.path.islink(path):
        raise OSError('unsafe capture attachment directory: ' + path)
    os.chmod(path, 0o700)
    return path


def safe_attachment_name(part, index):
    """Return a flat display-safe filename for an image or audio part."""
    name = dec(part.get_filename())
    name = os.path.basename(name.replace('\\', '/')) if name else ''
    name = re.sub(r'[^A-Za-z0-9._ -]+', '_', name).strip(' .')[:120]
    if name:
        return name
    subtype = re.sub(r'[^a-z0-9]+', '', part.get_content_subtype().lower()) or 'bin'
    return 'attachment-%d.%s' % (index, subtype)


def save_media_attachments(uid, msg):
    """Save image/audio MIME attachments idempotently; return their paths."""
    saved = []
    try:
        attachments = list(msg.iter_attachments())
    except Exception:
        attachments = []
    directory = None
    for index, part in enumerate(attachments, 1):
        if part.get_content_maintype() not in ('image', 'audio'):
            continue
        payload = part.get_payload(decode=True)
        if payload is None:
            continue
        if directory is None:
            directory = capture_dir(uid)
        name = safe_attachment_name(part, index)
        stem, ext = os.path.splitext(name)
        path = os.path.join(directory, name)
        suffix = 2
        while os.path.lexists(path):
            try:
                if not os.path.islink(path) and os.path.isfile(path):
                    with open(path, 'rb') as existing:
                        if existing.read() == payload:
                            break
            except OSError:
                pass
            path = os.path.join(directory, '%s-%d%s' % (stem, suffix, ext))
            suffix += 1
        if not os.path.exists(path):
            flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL
            fd = os.open(path, flags, 0o600)
            with os.fdopen(fd, 'wb') as out:
                out.write(payload)
        os.chmod(path, 0o600)
        saved.append(path)
    return saved


def print_full(uid, raw):
    mi = email.message_from_bytes(raw, policy=email.policy.default)
    body = printable(full_text(mi))
    attachments = save_media_attachments(uid, mi) if os.environ.get('FM_MAIL_SAVE_MEDIA') == '1' else []
    limit = body_max()
    print('Uid:', uid)
    print('From:', clean(dec(mi.get('From'))))
    print('To:', clean(dec(mi.get('To'))))
    print('Date:', clean(dec(mi.get('Date'))))
    print('Subj:', clean(dec(mi.get('Subject'))))
    for value in mi.get_all('Authentication-Results', []):
        print('Authentication-Results: %s' % clean(dec(value)))
    for path in attachments:
        print('Attachment:', path)
    print()
    if not body:
        print('(body unavailable)')
    elif len(body) > limit:
        print(body[:limit])
        print('[truncated: showed %d of %d characters; raise FM_MAIL_BODY_MAX to see more]'
              % (limit, len(body)))
    else:
        print(body)


def cmd_read_one(args):
    """read --id <uid>: print one message's full body."""
    uid = args[1] if len(args) == 2 and args[0] == '--id' else ''
    if not uid.isdigit() or int(uid) < 1:
        print('usage: fm-mail.sh read [--id <uid>]')
        return 1
    try:
        m = connect_mailbox()
        m.select('INBOX')
        typ, msg = m.uid('fetch', uid.encode(), '(BODY.PEEK[])')
        try:
            m.logout()
        except Exception:
            pass
        if typ != 'OK' or not msg or not msg[0] or not msg[0][1]:
            print('fm-mail read: message uid %s could not be fetched' % uid)
            return 1
        print_full(uid, msg[0][1])
        return 0
    except Exception as e:
        print('fm-mail read error:', e)
        return 1


def cmd_read():
    try:
        m = connect_mailbox()
        m.select('INBOX')
        typ, data = m.uid('search', None, 'UNSEEN')
        ids = (data[0] or b'').split()
        if not ids:
            print('(no unseen mail)')
            m.logout()
            return 0
        for i in ids[-READ_LIMIT:]:
            uid = i.decode() if isinstance(i, bytes) else str(i)
            typ, msg = m.uid('fetch', i, '(BODY.PEEK[])')
            if typ != 'OK' or not msg or not msg[0] or not msg[0][1]:
                print('---')
                print('Uid:', uid)
                print('From:', '(unfetchable)')
                print('Date:', '')
                print('Subj:', 'unfetchable body - see fm-mail read')
                print('Body:', '(body unavailable)')
                continue
            mi = email.message_from_bytes(msg[0][1])
            print('---')
            print('Uid:', uid)
            print('From:', dec(mi.get('From')))
            print('Date:', dec(mi.get('Date')))
            print('Subj:', dec(mi.get('Subject')))
            preview = body_preview(mi)
            if preview:
                first = preview.splitlines()[0]
                print('Body:', (first[:MAX_PREVIEW] if first else ''))
            else:
                print('Body:', '(body unavailable)')
        try:
            m.logout()
        except Exception:
            pass
        return 0
    except Exception as e:
        print('fm-mail read error:', e)
        return 1


def cmd_send(to, subj, body):
    try:
        if body == '-':
            body = sys.stdin.read().rstrip('\n')
        m = EmailMessage()
        m['From'] = USER
        m['To'] = to
        m['Subject'] = subj
        m['Date'] = formatdate(localtime=True)
        m.set_content(body)
        with smtplib.SMTP_SSL(STH, STP, context=CTX, timeout=MAIL_TIMEOUT) as s:
            s.login(USER, PW)
            s.send_message(m)
        print('sent to', to)
        return 0
    except Exception as e:
        print('fm-mail send error:', e)
        return 1


def cmd_seen(cursor_path):
    line = open(cursor_path).read().strip() if os.path.exists(cursor_path) else '(none)'
    print('cursor:', line)
    return 0


def load_cursor(cursor_path):
    """Return (stored_generation, seen_uids) from the local cursor file."""
    stored_gen = ''
    seen = set()
    if not os.path.exists(cursor_path):
        return stored_gen, seen
    with open(cursor_path, encoding='utf-8', errors='replace') as f:
        for line in f:
            line = line.strip()
            if not line:
                continue
            if line.startswith('uidvalidity='):
                stored_gen = line.split('=', 1)[1]
            else:
                seen.add(line)
    return stored_gen, seen


def load_retry(retry_path):
    """Return (retry_set, retry_order) from the local retry file."""
    retry = set()
    ordered = []
    if not retry_path or not os.path.exists(retry_path):
        return retry, ordered
    with open(retry_path, encoding='utf-8', errors='replace') as f:
        for line in f:
            uid = line.strip()
            if not uid or uid in retry:
                continue
            retry.add(uid)
            ordered.append(uid)
    return retry, ordered


def load_retry_pos(pos_path, n):
    """Return the durable retry-scan start position, clamped into range."""
    if not pos_path:
        return 0
    try:
        pos = int(open(pos_path).read().strip() or '0')
    except (OSError, ValueError):
        return 0
    if n <= 0:
        return 0
    return pos % n


def retry_scan_window(order, pos, window):
    """Take the bounded retry scan starting at the durable position, wrapping
    around the end of the retry file. cmd_poll_list owns when and by how much
    the durable position advances after this window is considered."""
    if not order:
        return []
    start = pos % len(order)
    rotated = order[start:] + order[:start]
    if len(order) <= window:
        return rotated
    return rotated[:window]


def save_retry_pos(pos_path, order_len, window, pos):
    """Persist the next retry-scan start position: (pos + window) mod order_len.
    cmd_poll_list owns what window means on each persist path. A failed write
    propagates so the poll fails closed rather than silently restarting the
    retry scan at the same head every poll."""
    if not pos_path:
        return
    if order_len <= 0:
        next_pos = 0
    else:
        next_pos = (pos + window) % order_len
    with open(pos_path, 'w', encoding='utf-8') as f:
        f.write(str(next_pos) + '\n')


def load_turn(path):
    """Return the durable alternating-turn flag (0=new,1=retry) for a single
    contended slot."""
    if not path:
        return 0
    try:
        return int(open(path).read().strip() or '0') % 2
    except (OSError, ValueError):
        return 0


def save_turn(path, turn):
    """Persist the alternating-turn flag. A failed write propagates so the
    poll fails closed rather than silently selecting the same class forever."""
    if not path:
        return
    with open(path, 'w', encoding='utf-8') as f:
        f.write(str(turn % 2) + '\n')


def cmd_poll_list():
    # Bound the expensive header fetches: only uids not already recorded in the
    # cursor are considered as new, then previously unfetchable retry-set uids
    # (already in the cursor) are fetched again so a transient IMAP failure
    # cannot permanently replace real metadata with degraded placeholders. A
    # bounded window of candidates is scanned to fill the per-poll cap, new
    # uids first so a large retry backlog can never starve new mail.
    cap = int(os.environ.get('FM_MAIL_POLL_MAX_WAKES') or '20')
    if cap < 1:
        cap = 20
    stored_gen, seen = load_cursor(os.environ.get('FM_MAIL_CURSOR', ''))
    retry, retry_order = load_retry(os.environ.get('FM_MAIL_RETRY', ''))
    retry_pos_path = os.environ.get('FM_MAIL_RETRY_POS', '')
    retry_pos = load_retry_pos(retry_pos_path, len(retry_order))
    m = None
    try:
        m = connect_mailbox()
        m.select('INBOX')
        ur = m.untagged_responses.get('UIDVALIDITY')
        uidv = clean(ur[-1].decode()) if ur else ''
        # Keep the server-side candidate set proportional to arrivals since
        # this home's cursor. A same-generation cursor proves every uid up to
        # its greatest recorded value has already been considered; older
        # degraded messages are fetched separately through the retry set.
        seen_numbers = [int(u) for u in seen if u.isdigit()]
        last_seen = max(seen_numbers) if seen_numbers else None
        if uidv and uidv == stored_gen and last_seen is not None:
            uid_start = str(last_seen + 1) + ':*'
            typ, data = m.uid('search', None, 'UID', uid_start, 'UNSEEN')
        else:
            typ, data = m.uid('search', None, 'UNSEEN')
        unseen = []
        for x in (data[0] or b'').split():
            uid = x.decode() if isinstance(x, bytes) else str(x)
            unseen.append(uid)
        if uidv and uidv == stored_gen:
            # Same mailbox generation: skip uids this home already surfaced so
            # the fetch budget goes to genuinely new mail. Retry-set uids are
            # only meaningful for this generation.
            new_uids = [u for u in unseen
                        if u not in seen and
                        (last_seen is None or
                         (u.isdigit() and int(u) > last_seen))]
        else:
            # On a generation change the cursor and retry set are stale, so
            # list everything as new and ignore retry membership; bash clears
            # both files before the wake loop.
            new_uids = list(unseen)
            retry = set()
            retry_order = []
        # Bound the expensive fetch work with a window, applied to each class
        # separately so a large new-mail backlog cannot slice retry candidates
        # out of the scan. The retry scan starts at a durable position; the
        # persist block below owns when that position advances.
        window = max(cap * 4, cap + 10)
        new_candidates = new_uids[:window]
        # Only a retry uid that is already surfaced (in the cursor) is a pure
        # retry re-fetch. A retry-set uid that is not yet in the cursor is a
        # degraded wake that failed to record - it stays a new candidate so
        # the next poll surfaces it again as degraded instead of silently
        # dropping it. The window itself (regardless of seen membership) is
        # kept so a scan window of only unseen uids can still advance the
        # durable cursor past itself, never stalling the march over the whole
        # retry set.
        retry_window = retry_scan_window(retry_order, retry_pos, window)
        retry_candidates = [u for u in retry_window if u in seen]
        turn_path = os.environ.get('FM_MAIL_TURN', '')
        next_turn = None
        if cap == 1 and new_candidates and retry_candidates:
            # A single contended slot alternates between new surfacing and
            # retry recovery, so a sustained new-mail flood can never starve
            # recovered metadata indefinitely, and a retry backlog can never
            # delay new mail for more than one poll.
            if load_turn(turn_path) == 0:
                new_budget, retry_budget = 1, 0
                next_turn = 1
            else:
                new_budget, retry_budget = 0, 1
                next_turn = 0
        else:
            # Reserve a quarter of the cap (at least one) for retry successes
            # so a sustained new-mail flood cannot starve recovered metadata,
            # but never let the reservation fully suppress new mail: when both
            # classes have candidates, new mail always keeps at least one slot.
            retry_budget = max(1, cap // 4) if retry_candidates else 0
            new_budget = cap - retry_budget
        out = []
        new_emitted = 0
        retry_emitted = 0
        retry_examined = 0
        retry_idx = -1
        first_retry_emitted_index = -1
        for u in new_candidates + retry_candidates:
            is_retry = u in retry and u in seen
            if is_retry:
                retry_idx += 1
            if is_retry:
                if retry_emitted >= retry_budget:
                    # Past the retry budget: leave this candidate in the scan
                    # (do not advance past it) so a later poll reaches it once
                    # budget frees up. Advancing the durable position by the
                    # full window while emitting only the budgeted prefix would
                    # revisit the same prefix forever and strand later
                    # recovered uids (a scan is a cursor over the whole retry
                    # set, and every uid must be reachable).
                    continue
                retry_examined += 1
            elif new_emitted >= new_budget:
                continue
            # A raised or empty FETCH is treated as a failure for THIS uid only,
            # so one bad message can never abort the bounded scan: a new uid is
            # surfaced degraded, a retry uid is left for a later scan step, and
            # the scan advances.
            try:
                typ, msg = m.uid('fetch', u.encode(), '(BODY.PEEK[HEADER])')
                if typ != 'OK' or not msg or not msg[0]:
                    raise ValueError('no header data')
                mi = email.message_from_bytes(msg[0][1])
                uid = clean(u)
                idate = clean(dec(mi.get('Date')))
                subj = clean(dec(mi.get('Subject')))
                fr = clean(dec(mi.get('From')))
                route = 'toss' if any(
                    addr.split('@')[0].lower().endswith('+toss')
                    for _, addr in getaddresses([str(v) for v in mi.get_all('To', [])])
                ) else ''
            except Exception:
                if is_retry:
                    continue
                out.append((clean(u), '', '(no header)',
                            'unfetchable header - see fm-mail read', 'degraded', ''))
                new_emitted += 1
                continue
            status = 'retry' if is_retry else 'ok'
            out.append((uid, idate, fr, subj, status, route))
            if is_retry:
                retry_emitted += 1
                if first_retry_emitted_index == -1:
                    first_retry_emitted_index = retry_idx
            else:
                new_emitted += 1
        # Finish every IMAP round-trip before emit or persist so a hung
        # logout cannot run after the retry-scan position advances. Then emit
        # the mailbox generation guard and each message row (uid, date, from,
        # subject, status, route) so the bash layer diffs against the cursor and the
        # retry set. Flush stdout before persisting: under a pipe CPython
        # block-buffers, and a timeout kill would otherwise discard unflushed
        # rows after the position had already advanced. An interruption
        # between emission and the position write must never advance the
        # cursor over rows that never reached the bash wake layer. A failed
        # position write still fails the poll loudly, so the same bounded
        # window is re-scanned on the next poll rather than silently
        # restarting from the old head. The persist block below owns when the
        # retry-scan position advances, including under a new-mail flood.
        try:
            m.logout()
        except Exception:
            pass
        m = None
        print('uidvalidity\t%s' % uidv)
        for row in out:
            print('\t'.join(row))
        sys.stdout.flush()
        # The retry-scan cursor must keep marching so every retry uid is
        # reachable, but it must never advance past a uid whose wake did not
        # durably publish. Rows are handed to the bash wake layer immediately
        # below; Python cannot observe whether every wake_for succeeded, so the
        # durable position advances only up to (never past) the first emitted
        # retry uid. If that uid's wake fails to publish, it stays at the head
        # of the scan for the next poll; if the wake succeeds, the bash layer
        # removes it from the retry set and the same numeric start scans the
        # next remaining uid. Advance is keyed off whether a retry row was
        # emitted (first_retry_emitted_index), never off whether `out` is
        # empty: new-mail rows filling the poll must not stall the retry
        # cursor (Greptile 'Retry window stops progressing'). When no retry
        # row was emitted, candidates were examined (unfetchable) or the
        # window held only unseen uids, and the position advances so the
        # scan does not stall. An emitted retry at index 0 leaves the
        # position unchanged, same as landing on that uid.
        # Three cases advance it:
        #  1. budget > 0 and a retry row was emitted past index 0 -> by the
        #     number of unfetchable retry candidates before the first emitted
        #     one, landing the cursor on that uid (never past it).
        #  2. budget > 0 but no retry row emitted -> by the candidates actually
        #     examined within budget (fetched or unfetchable), never the full
        #     window (Greptile 'Retry cursor skips candidates'), even when
        #     new-mail rows fill `out`.
        #  3. budget == 0 because the window held only unseen uids (none
        #      qualified as a seen retry) -> by the scanned window itself, so
        #      a leading stale window cannot stall the march and strand a
        #      later eligible retry uid (Greptile 'Retry cursor stalls
        #      permanently'), even when new-mail rows fill `out`.
        # A cap=1 new-mail turn (qualifiers exist but yield deliberately,
        # retry_budget 0 with retry_candidates non-empty) leaves the position
        # unchanged so an unexamined window is never skipped.
        if retry_budget > 0 and len(retry_candidates) > 0:
            if first_retry_emitted_index > 0:
                save_retry_pos(retry_pos_path, len(retry_order),
                               first_retry_emitted_index, retry_pos)
            elif first_retry_emitted_index < 0:
                save_retry_pos(retry_pos_path, len(retry_order),
                               max(1, retry_examined), retry_pos)
        elif len(retry_window) > 0 and len(retry_candidates) == 0:
            save_retry_pos(retry_pos_path, len(retry_order),
                           len(retry_window), retry_pos)
        # Persist the cap-one alternation turn only after the rows are emitted
        # and flushed, so a kill between the decision and the emit can never
        # skip an unspent turn.
        if next_turn is not None:
            save_turn(turn_path, next_turn)
        return 0
    except Exception as e:
        # stderr, not stdout: the bash poll's command substitution captures
        # stdout, so a poll error printed to stdout is swallowed with the list
        # and the poll dies rc=1 with nothing left to report.
        print('fm-mail poll error:', e, file=sys.stderr)
        return 1
    finally:
        if m is not None:
            try:
                m.logout()
            except Exception:
                pass


def main():
    cmd = sys.argv[1] if len(sys.argv) > 1 else ''
    if cmd == 'read':
        if len(sys.argv) > 2:
            return cmd_read_one(sys.argv[2:])
        return cmd_read()
    if cmd == 'send':
        if len(sys.argv) < 5:
            return 1
        return cmd_send(sys.argv[2], sys.argv[3], sys.argv[4])
    if cmd == 'seen':
        return cmd_seen(sys.argv[2] if len(sys.argv) > 2 else '')
    if cmd == 'poll_list':
        return cmd_poll_list()
    raise SystemExit('unknown command')


if __name__ == '__main__':
    sys.exit(main())