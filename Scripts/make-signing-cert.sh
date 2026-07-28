#!/bin/bash
# Create a self-signed code-signing identity in the login keychain.
#
# Why this exists: macOS binds the audio-capture permission to the app's code signature.
# Ad-hoc signatures (`codesign -s -`) change on every build, so the permission would have
# to be granted again after each rebuild. A stable self-signed identity fixes that. It is
# only trusted on this machine — distribution needs a real Developer ID.

set -euo pipefail

CERT_NAME="${1:-VolMixer Local Signing}"
WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

echo "Creating self-signed code-signing identity: $CERT_NAME"

cat > "$WORK_DIR/cert.conf" <<EOF
[ req ]
distinguished_name = dn
prompt             = no
x509_extensions    = ext

[ dn ]
CN = $CERT_NAME

[ ext ]
basicConstraints     = critical,CA:false
keyUsage             = critical,digitalSignature
extendedKeyUsage     = critical,codeSigning
EOF

openssl req -x509 -newkey rsa:2048 -sha256 -days 3650 -nodes \
	-keyout "$WORK_DIR/key.pem" \
	-out "$WORK_DIR/cert.pem" \
	-config "$WORK_DIR/cert.conf" 2>/dev/null

openssl pkcs12 -export \
	-inkey "$WORK_DIR/key.pem" \
	-in "$WORK_DIR/cert.pem" \
	-out "$WORK_DIR/identity.p12" \
	-passout pass:volmixer 2>/dev/null

KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"

# -T /usr/bin/codesign lets codesign use the key without a prompt on every build.
security import "$WORK_DIR/identity.p12" \
	-k "$KEYCHAIN" \
	-P volmixer \
	-T /usr/bin/codesign \
	-T /usr/bin/security

# Trust it for code signing. This needs an admin password once.
echo "Adding the certificate to the trust settings (asks for your password)."
sudo security add-trusted-cert -d -r trustRoot \
	-p codeSign \
	-k /Library/Keychains/System.keychain \
	"$WORK_DIR/cert.pem"

# Without this, codesign triggers a keychain-access dialog on every single build.
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "" "$KEYCHAIN" >/dev/null 2>&1 || \
	echo "note: could not set the key partition list; you may be prompted to allow keychain access on first sign."

echo
echo "Done. Identity available to codesign:"
security find-identity -v -p codesigning | grep -F "$CERT_NAME" || true
