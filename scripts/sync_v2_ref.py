#!/usr/bin/env python3
"""Reference implementation of NET SSH sync v2 (docs/sync-v2-format.md).

Generates testdata/sync-v2/ so the Swift and Kotlin code can be checked against the same files.
Run: python3 -I scripts/sync_v2_ref.py testdata/sync-v2
"""
import base64, hashlib, json, os, sys
from cryptography.hazmat.primitives.ciphers.aead import AESGCM

TOMB_TTL = 180 * 86400_000

def derive(password, salt, iters=210000):
    return hashlib.pbkdf2_hmac("sha256", password.encode(), salt, iters, 32)

def seal(key, plain: bytes, aad: str, iv=None):
    iv = iv or os.urandom(12)
    ct = AESGCM(key).encrypt(iv, plain, aad.encode())
    return "v2." + base64.b64encode(iv).decode() + "." + base64.b64encode(ct).decode()

def unseal(key, s: str, aad: str) -> bytes:
    p = s.split(".")
    assert len(p) == 3 and p[0] == "v2"
    return AESGCM(key).decrypt(base64.b64decode(p[1]), base64.b64decode(p[2]), aad.encode())

def canon(o):
    return json.dumps(o, sort_keys=True, separators=(",", ":"), ensure_ascii=False)

def k(r):
    return r["kind"] + "/" + r["id"]

def better(a, b):
    """True if record a beats record b."""
    if a["updatedAt"] != b["updatedAt"]:
        return a["updatedAt"] > b["updatedAt"]
    if a["deleted"] != b["deleted"]:
        return a["deleted"]
    return a["by"] > b["by"]

def same(a, b):
    return a["updatedAt"] == b["updatedAt"] and a["by"] == b["by"] and a["deleted"] == b["deleted"]

def merge(device, now, kinds, local, present, ledger, remotes):
    """kinds: record kinds this app understands; local: {key: data}; present: keys the app has
    (syncable or not); ledger/remotes: record lists.
    Returns (winners sorted by key, toApply keys)."""
    led = {k(r): r for r in ledger}
    remote_keys = {k(r) for r in remotes}
    mine = {}
    for key, data in local.items():
        kind, id_ = key.split("/", 1)
        l = led.get(key)
        merged = dict(l["data"]) if l and not l["deleted"] and l.get("data") else {}
        merged.update(data)
        if l and not l["deleted"] and canon(l.get("data")) == canon(merged):
            mine[key] = {**l, "data": merged}
        elif l is None and key in remote_keys:
            mine[key] = {"kind": kind, "id": id_, "updatedAt": 0, "by": device, "deleted": False, "data": merged}
        else:
            mine[key] = {"kind": kind, "id": id_, "updatedAt": now, "by": device, "deleted": False, "data": merged}
    for key, l in led.items():
        if key in mine:
            continue
        if l["deleted"] or l["kind"] not in kinds:
            mine[key] = l  # tombstone, or a kind this app doesn't know: keep unchanged
        elif key in present:
            mine[key] = l  # present but not syncable (e.g. key without private key): keep as is
        else:
            mine[key] = {"kind": l["kind"], "id": l["id"], "updatedAt": now, "by": device, "deleted": True}
    win = dict(mine)
    for r in remotes:
        key = k(r)
        if key not in win or better(r, win[key]):
            win[key] = r
    apply = []
    for key, w in win.items():
        m = mine.get(key)
        if m is not None and same(w, m):
            continue
        if w["deleted"] and key not in present:
            continue
        apply.append(key)
    win = {key: w for key, w in win.items() if not (w["deleted"] and now - w["updatedAt"] > TOMB_TTL)}
    winners = [strip(win[key]) for key in sorted(win)]
    return winners, sorted(apply)

def strip(r):
    out = {"kind": r["kind"], "id": r["id"], "updatedAt": r["updatedAt"], "by": r["by"], "deleted": r["deleted"]}
    if not r["deleted"]:
        out["data"] = r.get("data") or {}
    return out

def rec(kind, id_, t, by, data=None, deleted=False):
    r = {"kind": kind, "id": id_, "updatedAt": t, "by": by, "deleted": deleted}
    if not deleted:
        r["data"] = data
    return r

def group_uuid(name):
    b = bytearray(hashlib.md5(("group:" + name).encode()).digest())
    b[6] = (b[6] & 0x0F) | 0x30
    b[8] = (b[8] & 0x3F) | 0x80
    h = b.hex()
    return f"{h[0:8]}-{h[8:12]}-{h[12:16]}-{h[16:20]}-{h[20:32]}"

def cases():
    A, B, C = "aaaaaaaa-0000-4000-8000-000000000001", "bbbbbbbb-0000-4000-8000-000000000002", "cccccccc-0000-4000-8000-000000000003"
    H1 = "11111111-1111-4111-8111-111111111111"
    H2 = "22222222-2222-4222-8222-222222222222"
    K1 = "33333333-3333-4333-8333-333333333333"
    T0, NOW = 1765000000000, 1765612800000
    h1 = {"label": "Contabo", "hostname": "1.2.3.4", "port": 22}
    h1b = {"label": "Contabo VPS", "hostname": "1.2.3.4", "port": 22}
    out = []
    KINDS = ["host", "group", "key", "identity", "snippet", "forward", "known", "settings"]
    def case(name, device, local, present, ledger, remotes, kinds=KINDS):
        w, a = merge(device, NOW, set(kinds), local, set(present), ledger, remotes)
        out.append({"name": name, "device": device, "now": NOW, "kinds": kinds, "local": local, "present": sorted(present),
                    "ledger": ledger, "remotes": remotes, "expectWinners": w, "expectApply": a})
    case("new local item is stamped now", A, {f"host/{H1}": h1}, [f"host/{H1}"], [], [])
    case("unchanged local item keeps ledger time", A, {f"host/{H1}": h1}, [f"host/{H1}"], [rec("host", H1, T0, B, h1)], [])
    case("local edit beats older remote", A, {f"host/{H1}": h1b}, [f"host/{H1}"], [rec("host", H1, T0, B, h1)], [rec("host", H1, T0, B, h1)])
    case("remote edit applies when local unchanged", A, {f"host/{H1}": h1}, [f"host/{H1}"], [rec("host", H1, T0, A, h1)], [rec("host", H1, T0 + 5, B, h1b)])
    case("new device: remote copy wins over local copy with no ledger", A, {f"host/{H1}": h1}, [f"host/{H1}"], [], [rec("host", H1, T0, B, h1b)])
    case("local delete becomes tombstone", A, {}, [], [rec("host", H1, T0, A, h1)], [rec("host", H1, T0, A, h1)])
    case("remote tombstone deletes local", A, {f"host/{H1}": h1}, [f"host/{H1}"], [rec("host", H1, T0, A, h1)], [rec("host", H1, T0 + 1, B, deleted=True)])
    case("tie: tombstone beats live", A, {f"host/{H1}": h1}, [f"host/{H1}"], [rec("host", H1, T0, A, h1)], [rec("host", H1, T0, B, deleted=True)])
    case("tie: larger by wins", A, {f"host/{H1}": h1}, [f"host/{H1}"], [rec("host", H1, T0, A, h1)], [rec("host", H1, T0, C, h1b), rec("host", H1, T0, B, {"label": "B", "hostname": "x", "port": 1})])
    case("unknown data keys kept", A, {f"host/{H1}": h1}, [f"host/{H1}"], [rec("host", H1, T0, B, {**h1, "future": [1, 2]})], [])
    case("unknown kind kept and not applied", A, {}, [], [rec("vaultnote", "x", T0, B, {"text": "hi"})], [])
    case("present but unsyncable key not tombstoned", A, {}, [f"key/{K1}"], [rec("key", K1, T0, A, {"label": "k"})], [])
    case("old tombstone pruned", A, {}, [], [rec("host", H2, NOW - TOMB_TTL - 1, B, deleted=True)], [])
    case("remote new item applied", A, {}, [], [], [rec("snippet", H2, T0, B, {"name": "df", "script": "df -h", "package": ""})])
    case("app without identities keeps identity records", A, {}, [], [rec("identity", K1, T0, B, {"label": "me", "username": "root", "keyId": None, "password": None})], [],
         kinds=["host", "group", "key", "snippet", "forward", "known", "settings"])
    return out

def main(outdir):
    os.makedirs(outdir, exist_ok=True)
    password = "correct horse battery staple"
    salt = bytes(range(16))
    key = derive(password, salt)
    dev = "dddddddd-0000-4000-8000-000000000004"
    fixed_iv = bytes([7] * 12)
    header = {"v": 2, "kdf": "pbkdf2-sha256", "iter": 210000, "salt": base64.b64encode(salt).decode(),
              "check": seal(key, b"netssh-vault-check", "vault.json", fixed_iv)}
    devfile = {"v": 2, "device": dev, "name": "Test Pixel", "platform": "android", "writtenAt": 1765612800000,
               "records": [
                   rec("group", group_uuid("Servers"), 1765612800000, dev, {"name": "Servers"}),
                   rec("host", "11111111-1111-4111-8111-111111111111", 1765612800000, dev,
                       {"label": "Contabo", "hostname": "203.0.113.10", "port": 22, "username": "root", "groupId": group_uuid("Servers"),
                        "tags": ["prod"], "identityId": None, "keyId": None, "startupSnippetId": None, "jumpHostId": None,
                        "backspaceCtrlH": False, "agentForwarding": False, "useMosh": False, "useTelnet": False,
                        "charset": "utf-8", "env": {"LANG": "en_US.UTF-8"}, "password": "s3cret ✓"}),
                   rec("host", "22222222-2222-4222-8222-222222222222", 1765600000000, dev, deleted=True),
               ]}
    name = f"dev-{dev}.nsv"
    with open(os.path.join(outdir, "vault.json"), "w") as f:
        f.write(canon(header))
    with open(os.path.join(outdir, name), "w") as f:
        f.write(seal(key, canon(devfile).encode(), name, bytes([9] * 12)))
    with open(os.path.join(outdir, "expected-device.json"), "w") as f:
        json.dump(devfile, f, indent=1, sort_keys=True, ensure_ascii=False)
    with open(os.path.join(outdir, "fixture.json"), "w") as f:
        json.dump({"password": password, "keyHex": key.hex(), "deviceFile": name, "groupUuidServers": group_uuid("Servers")}, f, indent=1)
    with open(os.path.join(outdir, "merge-cases.json"), "w") as f:
        json.dump(cases(), f, indent=1, sort_keys=True, ensure_ascii=False)
    # self-check
    assert unseal(key, header["check"], "vault.json") == b"netssh-vault-check"
    print("wrote", outdir, "key", key.hex()[:16], "...")

if __name__ == "__main__":
    main(sys.argv[1])
