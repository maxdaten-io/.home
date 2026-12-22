import base64, json, subprocess, sys, time
b = lambda x: base64.urlsafe_b64encode(x).rstrip(b"=").decode()
def mint(sub, aud, iss="https://issuer.daytona-like.test", ttl=300, kid="daytona-like-1"):
    h = {"alg": "ES256", "typ": "JWT", "kid": kid}
    now = int(time.time())
    c = {"iss": iss, "sub": sub, "aud": aud, "iat": now, "nbf": now, "exp": now + ttl, "label_bot": "42"}
    si = (b(json.dumps(h).encode()) + "." + b(json.dumps(c).encode())).encode()
    der = subprocess.run(["openssl", "dgst", "-sha256", "-sign", "secrets/es.key"], input=si, capture_output=True).stdout
    # DER ECDSA -> raw r||s
    i = 3 if der[1] < 0x80 else 4
    rl = der[i]; r = der[i+1:i+1+rl]; j = i+1+rl+1; sl = der[j]; s_ = der[j+1:j+1+sl]
    r = r[-32:].rjust(32, b"\0"); s_ = s_[-32:].rjust(32, b"\0")
    return si.decode() + "." + b(r + s_)
