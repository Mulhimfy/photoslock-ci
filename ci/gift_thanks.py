# Two thank-you codes for this phone's invite code, made the way two other
# phones would make them (Photos Lock round 4, gifts from friends).
#   python3 ci/gift_thanks.py <app>/src/data/invites.js <ui dump of the Gifts screen>
# The keys are read from the app's own source at run time (the private
# checkout); nothing about them is kept in this repository.
import hashlib, hmac, re, sys

src = open(sys.argv[1], encoding='utf-8').read()
ui = open(sys.argv[2], encoding='utf-8', errors='ignore').read()
keys = dict(re.findall(r"const (KEY_[A-Z]+) = '([^']+)';", src))
B32 = '0123456789ABCDEFGHJKMNPQRSTVWXYZ'

def b32(data, n):
    out, acc, bits = '', 0, 0
    for byte in data:
        acc = (acc << 8) | byte
        bits += 8
        while bits >= 5 and len(out) < n:
            out += B32[(acc >> (bits - 5)) & 31]
            bits -= 5
        acc &= (1 << bits) - 1
        if len(out) >= n:
            break
    return out

def mac(key, msg):
    return hmac.new(key.encode(), msg.encode(), hashlib.sha256).digest()

m = re.search(r'text="([0-9A-Z]{4})-([0-9A-Z]{3})"', ui)
if not m or 'KEY_TAG' not in keys or 'KEY_THANKS' not in keys:
    sys.exit(1)
code = m.group(1) + m.group(2)
out = []
for i in (1, 2):
    tag = b32(mac(keys['KEY_TAG'], f'a:ci-friend-{i}'), 5)
    t = tag + b32(mac(keys['KEY_THANKS'], f'{code}|{tag}'), 5)
    out.append(f'{t[:5]}-{t[5:]}')
print(' '.join(out))
