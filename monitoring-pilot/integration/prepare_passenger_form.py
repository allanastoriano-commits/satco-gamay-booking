"""Offline production-candidate source transform. NEVER run against a live deployment.
Usage: python prepare_passenger_form.py /path/to/original/index.html /path/to/candidate/index.html
This only prepares the regular passenger form. It is not a release or a database migration.
"""
import argparse, hashlib, json
from pathlib import Path

EXPECTED = "a91d9cf106b454c9bc1eb5cb269ecc0170aea9ff"
REPLACEMENTS = json.loads("[[\"Contact Number <span class=\"required\">*</span></label><input id=\"contact\"\",\"Contact Number (optional)</label><input id=\"contact\"\"],[\"Pick-Up Point <span class=\"required\">*</span></label><div class=\"location-picker\"><input id=\"pickup\"\",\"Pick-Up Point (optional)</label><div class=\"location-picker\"><input id=\"pickup\"\"],[\"Drop-Off Point <span class=\"required\">*</span></label><div class=\"location-picker\"><input id=\"dropoff\"\",\"Drop-Off Point (optional)</label><div class=\"location-picker\"><input id=\"dropoff\"\"],[\"<option value=\"\">Select payment method</option>\\n            <option>Payment Upon Boarding</option><option>GCASH</option>\",\"<option selected>Payment Upon Boarding</option><option>GCASH</option>\"],[\"  if(!contact) return showMsg(\"regularMessage\",\"Please enter the contact number.\",\"error\");\\n\",\"\"],[\"  if(!pickup||!dropoff) return showMsg(\"regularMessage\",\"Please enter the pick-up and drop-off points.\",\"error\");\\n\",\"\"],[\"Type the full name of each passenger and one active contact number.\",\"Type the full name of each passenger. Contact number is optional.\"],[\"<strong>Set Pick-Up and Drop-Off Points.</strong> Tap the ▼ arrow to choose a saved location, or type another place in the field.\",\"<strong>Optional pick-up and drop-off points.</strong> Tap the ▼ arrow to choose a saved location, or type another place in the field.\"],[\"document.getElementById(\"payment\").value=\"\";\",\"document.getElementById(\"payment\").value=\"Payment Upon Boarding\";\"]]")

def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("original",type=Path)
    parser.add_argument("candidate",type=Path)
    args=parser.parse_args()
    if args.original.resolve()==args.candidate.resolve():
        raise SystemExit("Refusing in-place edit; use a separate candidate checkout.")
    if args.candidate.exists():
        raise SystemExit("Candidate already exists. Choose a new output path.")
    raw=args.original.read_bytes()
    fingerprint=hashlib.sha1(b"blob "+str(len(raw)).encode()+b"\0"+raw).hexdigest()
    if fingerprint != EXPECTED:
        raise SystemExit("Source version differs from the reviewed original; stop and re-audit.")
    source=raw.decode("utf-8")
    result=source
    for old,new in REPLACEMENTS:
        if result.count(old)!=1: raise SystemExit("Expected exactly one match: "+old[:90])
        result=result.replace(old,new)
    # Guard existing special-trip, inquiry, multi-seat, and payment receipt features.
    for marker in ("id=\"sContact\"","id=\"chatPassengerContact\"","book_satco_group","attach_satco_payment_receipt","cancel_satco_booking_items","gcashFile"):
        if marker not in result: raise SystemExit("Missing required feature: "+marker)
    args.candidate.parent.mkdir(parents=True,exist_ok=True)
    args.candidate.write_bytes(result.encode("utf-8"))
    print("Prepared form-only candidate, NOT for live deployment before matched backend tests.")

if __name__=="__main__": main()
