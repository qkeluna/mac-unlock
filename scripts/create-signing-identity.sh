#!/usr/bin/env bash
# One-time setup: creates a self-signed code signing certificate called
# "ProximityLock Self-Signed" in your login keychain.
#
# Why: macOS remembers the Accessibility permission per code signature. Signing
# every build with the same certificate means you grant the permission once and
# it keeps working after rebuilds. The certificate never leaves your Mac and is
# only trusted for code signing, by you.
#
# macOS will ask for your login password once, to trust the certificate.
set -euo pipefail

NAME="ProximityLock Self-Signed"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"

if security find-certificate -c "$NAME" >/dev/null 2>&1; then
  echo "✓ \"$NAME\" already exists."
  exit 0
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

cat > "$TMP/cert.cfg" <<CFG
[ req ]
distinguished_name = dn
x509_extensions    = ext
prompt             = no
[ dn ]
CN = $NAME
[ ext ]
basicConstraints     = critical, CA:false
keyUsage             = critical, digitalSignature
extendedKeyUsage     = critical, codeSigning
subjectKeyIdentifier = hash
CFG

# Apple's bundled LibreSSL writes PKCS#12 files that `security import` can read.
OPENSSL=/usr/bin/openssl
PASS="proximitylock"

echo "▸ Generating certificate…"
"$OPENSSL" req -x509 -newkey rsa:2048 -nodes -days 3650 \
  -keyout "$TMP/key.pem" -out "$TMP/cert.pem" -config "$TMP/cert.cfg" 2>/dev/null
"$OPENSSL" pkcs12 -export -inkey "$TMP/key.pem" -in "$TMP/cert.pem" \
  -name "$NAME" -out "$TMP/identity.p12" -passout "pass:$PASS"

echo "▸ Importing into the login keychain…"
security import "$TMP/identity.p12" -k "$KEYCHAIN" -P "$PASS" -T /usr/bin/codesign

echo "▸ Trusting it for code signing (macOS asks for your password)…"
security add-trusted-cert -r trustRoot -p codeSign -k "$KEYCHAIN" "$TMP/cert.pem"

echo "✓ Created \"$NAME\". Now run: ./scripts/build-app.sh --install"
echo "  Then re-add ProximityLock under Privacy & Security › Accessibility one last time."
