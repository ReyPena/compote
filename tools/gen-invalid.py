import sys, os

d = sys.argv[1]
os.makedirs(d, exist_ok=True)

cases = {
    "01-truncated-varint.bin": bytes([0x80]),
    "02-truncated-frame.bin": bytes([0x05, 0x00, 0x00]),
    "03-frame-too-large.bin": bytes([0x81, 0x80, 0x80, 0x08]),
    "04-malformed-message.bin": bytes([0x01, 0x08]),
    "05-length-overflow.bin": bytes([0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x01]),
    "06-varint-too-long.bin": bytes([0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80]),
}
reasons = {
    "01-truncated-varint.bin": "length varint has continuation bit set but stream ends",
    "02-truncated-frame.bin": "declared length 5 but only 2 body bytes present",
    "03-frame-too-large.bin": "declared length 16777217 exceeds MAX_FRAME_BYTES (16777216)",
    "04-malformed-message.bin": "body 0x08 is a varint tag for field 1 with no value",
    "05-length-overflow.bin": "10-byte length varint sets bit 63 (decodes to 2^63); must be rejected as too-large, not trap",
    "06-varint-too-long.bin": "length varint exceeds 64 bits (10 continuation bytes)",
}
for name, data in cases.items():
    open(os.path.join(d, name), "wb").write(data)
for name, why in reasons.items():
    open(os.path.join(d, name.replace(".bin", ".reason")), "w").write(why + "\n")
print("wrote", len(cases), "invalid fixtures")
