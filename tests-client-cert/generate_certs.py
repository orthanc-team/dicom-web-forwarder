'''
Generates a throw-away PKI for the tests: a CA, a server certificate for the destination Orthanc
and a client certificate (with and without password protection on the private key).
'''
import datetime
import pathlib

from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import rsa
from cryptography.x509.oid import ExtendedKeyUsageOID, NameOID


def _key():
    return rsa.generate_private_key(public_exponent=65537, key_size=2048)


def _name(cn):
    return x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, cn)])


def _pem_key(key, password=None):
    enc = (serialization.BestAvailableEncryption(password.encode())
           if password else serialization.NoEncryption())
    return key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.TraditionalOpenSSL, enc)


def _pem_crt(crt):
    return crt.public_bytes(serialization.Encoding.PEM)


def _build(subject, subject_key, issuer_name, issuer_key, is_ca=False, san=None, usage=None):
    # Subject/Authority Key Identifiers and KeyUsage are required by strict X.509 validation,
    # which is the default in Python >= 3.13 (VERIFY_X509_STRICT)
    now = datetime.datetime.now(datetime.timezone.utc)
    b = (x509.CertificateBuilder()
         .subject_name(subject).issuer_name(issuer_name).public_key(subject_key.public_key())
         .serial_number(x509.random_serial_number())
         .not_valid_before(now - datetime.timedelta(minutes=5))
         .not_valid_after(now + datetime.timedelta(days=2))
         .add_extension(x509.BasicConstraints(ca=is_ca, path_length=None), critical=True))
    b = b.add_extension(x509.SubjectKeyIdentifier.from_public_key(subject_key.public_key()), critical=False)
    b = b.add_extension(x509.AuthorityKeyIdentifier.from_issuer_public_key(issuer_key.public_key()), critical=False)
    if is_ca:
        b = b.add_extension(x509.KeyUsage(digital_signature=True, key_cert_sign=True, crl_sign=True,
                                          content_commitment=False, key_encipherment=False, data_encipherment=False,
                                          key_agreement=False, encipher_only=False, decipher_only=False), critical=True)
    else:
        b = b.add_extension(x509.KeyUsage(digital_signature=True, key_encipherment=True, key_cert_sign=False,
                                          crl_sign=False, content_commitment=False, data_encipherment=False,
                                          key_agreement=False, encipher_only=False, decipher_only=False), critical=True)
    if san:
        b = b.add_extension(x509.SubjectAlternativeName([x509.DNSName(n) for n in san]), critical=False)
    if usage:
        b = b.add_extension(x509.ExtendedKeyUsage([usage]), critical=False)
    return b.sign(issuer_key, hashes.SHA256())


def generate(out_dir, key_password="test-password"):
    out = pathlib.Path(out_dir)
    out.mkdir(parents=True, exist_ok=True)

    ca_key = _key()
    ca = _build(_name("test-ca"), ca_key, _name("test-ca"), ca_key, is_ca=True)

    srv_key = _key()
    srv = _build(_name("orthanc-destination"), srv_key, ca.subject, ca_key,
                 san=["orthanc-destination", "localhost"], usage=ExtendedKeyUsageOID.SERVER_AUTH)

    cli_key = _key()
    cli = _build(_name("dicom-web-forwarder"), cli_key, ca.subject, ca_key, usage=ExtendedKeyUsageOID.CLIENT_AUTH)

    # a certificate signed by another CA: must be rejected by the destination
    rogue_ca_key = _key()
    rogue_ca = _build(_name("rogue-ca"), rogue_ca_key, _name("rogue-ca"), rogue_ca_key, is_ca=True)
    rogue_key = _key()
    rogue = _build(_name("rogue-client"), rogue_key, rogue_ca.subject, rogue_ca_key,
                   usage=ExtendedKeyUsageOID.CLIENT_AUTH)

    files = {
        "ca.crt": _pem_crt(ca),
        # Orthanc's SslCertificate expects the certificate and its private key in the same PEM file
        "server.pem": _pem_crt(srv) + _pem_key(srv_key),
        "client.crt": _pem_crt(cli),
        "client.key": _pem_key(cli_key),
        "client-encrypted.key": _pem_key(cli_key, key_password),
        "rogue-client.crt": _pem_crt(rogue),
        "rogue-client.key": _pem_key(rogue_key),
    }
    for name, content in files.items():
        p = out / name
        p.write_bytes(content)
        # the files are bind-mounted in containers running as another uid: keep them readable
        p.chmod(0o644)
    return out


if __name__ == '__main__':
    print(generate(pathlib.Path(__file__).parent / "certs"))
