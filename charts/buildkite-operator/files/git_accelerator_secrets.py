"""Create the Git Accelerator's TLS and signing Secrets, and publish its certificate.

create generates a self-signed TLS certificate for SERVICE_HOST into TLS_SECRET
unless it exists, generates a signing key into SIGNING_SECRET when that is set
and missing, and copies the certificate into CONFIGMAP_NAME for runner Pods.
delete removes the ConfigMap, TLS_SECRET and SIGNING_SECRET when set.

The certificate is generated through the image's OpenSSL library, because the
Python image has no cryptography package and Helm would have to render the
private key to generate it in a template.
"""

import base64
import ctypes
import json
import os
import ssl
import sys
import urllib.error
import urllib.parse
import urllib.request


TOKEN_PATH = "/var/run/secrets/kubernetes.io/serviceaccount/token"
CA_PATH = "/var/run/secrets/kubernetes.io/serviceaccount/ca.crt"
CERTIFICATE = "tls.crt"
PRIVATE_KEY = "tls.key"
VALIDITY_DAYS = 3650
SIGNING_KEY_BYTES = 32


def request(method, path, body=None, content_type="application/json"):
    host = os.environ["KUBERNETES_SERVICE_HOST"]
    port = os.environ["KUBERNETES_SERVICE_PORT_HTTPS"]
    with open(TOKEN_PATH, encoding="utf-8") as token:
        authorization = f"Bearer {token.read().strip()}"
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(
        f"https://{host}:{port}{path}", data=data, method=method,
        headers={"Authorization": authorization, "Content-Type": content_type},
    )
    context = ssl.create_default_context(cafile=CA_PATH)
    try:
        with urllib.request.urlopen(req, context=context, timeout=10) as response:
            return response.status, json.loads(response.read() or b"{}")
    except urllib.error.HTTPError as error:
        return error.code, {}


def api_path(resource, name=""):
    namespace = urllib.parse.quote(os.environ["POD_NAMESPACE"], safe="")
    path = f"/api/v1/namespaces/{namespace}/{resource}"
    return f"{path}/{urllib.parse.quote(name, safe='')}" if name else path


def self_signed_certificate(host):
    """Returns a PEM certificate and PKCS #8 key for host, valid for VALIDITY_DAYS."""
    c = ctypes.CDLL("libcrypto.so.3")
    p, i = ctypes.c_void_p, ctypes.c_int
    for name, restype, argtypes in (
        ("EVP_PKEY_Q_keygen", p, None),
        ("X509_new", p, []),
        ("X509_set_version", i, [p, ctypes.c_long]),
        ("X509_get_serialNumber", p, [p]),
        ("BN_rand", i, [p, i, i, i]),
        ("BN_new", p, []),
        ("BN_to_ASN1_INTEGER", p, [p, p]),
        ("X509_getm_notBefore", p, [p]),
        ("X509_getm_notAfter", p, [p]),
        ("X509_gmtime_adj", p, [p, ctypes.c_long]),
        ("X509_set_pubkey", i, [p, p]),
        ("X509_get_subject_name", p, [p]),
        ("X509_NAME_add_entry_by_txt", i, [p, ctypes.c_char_p, i, ctypes.c_char_p, i, i, i]),
        ("X509_set_issuer_name", i, [p, p]),
        ("X509V3_EXT_conf_nid", p, [p, p, i, ctypes.c_char_p]),
        ("X509_add_ext", i, [p, p, i]),
        ("OBJ_txt2nid", i, [ctypes.c_char_p]),
        ("X509_sign", i, [p, p, p]),
        ("EVP_sha256", p, []),
        ("BIO_new", p, [p]),
        ("BIO_s_mem", p, []),
        ("BIO_ctrl", ctypes.c_long, [p, i, ctypes.c_long, p]),
        ("BIO_free", i, [p]),
        ("PEM_write_bio_X509", i, [p, p]),
        ("PEM_write_bio_PrivateKey", i, [p, p, p, p, i, p, p]),
    ):
        function = getattr(c, name)
        function.restype = restype
        if argtypes is not None:
            function.argtypes = argtypes

    def check(result, step):
        if not result:
            sys.exit(f"Could not generate the TLS certificate: {step} failed")
        return result

    key = check(c.EVP_PKEY_Q_keygen(None, None, b"EC", ctypes.c_char_p(b"P-256")), "key generation")
    cert = check(c.X509_new(), "X509_new")
    check(c.X509_set_version(cert, 2), "set version")
    serial = check(c.BN_new(), "BN_new")
    check(c.BN_rand(serial, 127, -1, 0), "serial number")
    check(c.BN_to_ASN1_INTEGER(serial, c.X509_get_serialNumber(cert)), "set serial number")
    # Valid from an hour ago, allowing for clock skew.
    check(c.X509_gmtime_adj(c.X509_getm_notBefore(cert), -3600), "set start")
    check(c.X509_gmtime_adj(c.X509_getm_notAfter(cert), VALIDITY_DAYS * 86400), "set expiry")
    check(c.X509_set_pubkey(cert, key), "set public key")
    subject = c.X509_get_subject_name(cert)
    check(c.X509_NAME_add_entry_by_txt(subject, b"CN", 0x1001, b"git-accelerator", -1, -1, 0), "set subject")
    check(c.X509_set_issuer_name(cert, subject), "set issuer")
    for name, value in (
        ("basicConstraints", b"critical,CA:FALSE"),
        ("keyUsage", b"critical,digitalSignature"),
        ("extendedKeyUsage", b"serverAuth"),
        ("subjectAltName", f"DNS:{host}".encode()),
    ):
        extension = check(c.X509V3_EXT_conf_nid(None, None, c.OBJ_txt2nid(name.encode()), value), name)
        check(c.X509_add_ext(cert, extension, -1), f"add {name}")
    check(c.X509_sign(cert, key, c.EVP_sha256()), "sign")

    def pem(write, *args):
        bio = check(c.BIO_new(c.BIO_s_mem()), "BIO_new")
        try:
            check(write(bio, *args) == 1, "PEM encoding")
            data = ctypes.c_char_p()
            length = c.BIO_ctrl(bio, 3, 0, ctypes.byref(data))  # BIO_CTRL_INFO
            return ctypes.string_at(data, length)
        finally:
            c.BIO_free(bio)

    return pem(c.PEM_write_bio_X509, cert), pem(c.PEM_write_bio_PrivateKey, key, None, None, 0, None, None)


def get_secret(name):
    status, secret = request("GET", api_path("secrets", name))
    if status == 404:
        return None
    if status != 200:
        sys.exit(f"Could not read Secret {name}: HTTP {status}")
    return secret.get("data", {})


def create_secret(name, data, secret_type, labels):
    body = {
        "apiVersion": "v1",
        "kind": "Secret",
        "metadata": {"name": name, "labels": labels},
        "type": secret_type,
        "data": {key: base64.b64encode(value).decode() for key, value in data.items()},
    }
    status, _ = request("POST", api_path("secrets"), body)
    if status == 201:
        print(f"Created Secret {name}", flush=True)
    elif status == 409:
        print(f"Using Secret {name} created concurrently", flush=True)
    else:
        sys.exit(f"Could not create Secret {name}: HTTP {status}")


def tls_certificate(name, host, labels):
    """Returns the TLS certificate, generating the Secret if it is missing."""
    data = get_secret(name)
    if data is None:
        certificate, private_key = self_signed_certificate(host)
        create_secret(name, {CERTIFICATE: certificate, PRIVATE_KEY: private_key}, "kubernetes.io/tls", labels)
        data = get_secret(name)
    else:
        print(f"Using existing Secret {name}", flush=True)
    if not data or CERTIFICATE not in data or PRIVATE_KEY not in data:
        sys.exit(f"Secret {name} has no {CERTIFICATE} or {PRIVATE_KEY}; delete it to generate a new certificate")
    return base64.b64decode(data[CERTIFICATE]).decode()


def ensure_signing_key(name, key, labels):
    data = get_secret(name)
    if data is None:
        create_secret(name, {key: base64.b64encode(os.urandom(SIGNING_KEY_BYTES))}, "Opaque", labels)
    elif key not in data:
        sys.exit(f"Secret {name} has no {key}; delete it to generate a new signing key")
    else:
        print(f"Using existing Secret {name}", flush=True)


def publish(name, certificate, labels):
    status, config_map = request("GET", api_path("configmaps", name))
    if status == 200:
        if config_map.get("data", {}).get(CERTIFICATE) == certificate:
            print(f"ConfigMap {name} is up to date", flush=True)
            return
        status, _ = request("PATCH", api_path("configmaps", name), {"data": {CERTIFICATE: certificate}},
                            content_type="application/merge-patch+json")
        if status != 200:
            sys.exit(f"Could not update ConfigMap {name}: HTTP {status}")
        print(f"Updated ConfigMap {name}", flush=True)
        return
    if status != 404:
        sys.exit(f"Could not read ConfigMap {name}: HTTP {status}")
    body = {
        "apiVersion": "v1",
        "kind": "ConfigMap",
        "metadata": {"name": name, "labels": labels},
        "data": {CERTIFICATE: certificate},
    }
    status, _ = request("POST", api_path("configmaps"), body)
    if status != 201:
        sys.exit(f"Could not create ConfigMap {name}: HTTP {status}")
    print(f"Created ConfigMap {name}", flush=True)


def delete(resource, kind, name):
    status, _ = request("DELETE", api_path(resource, name))
    if status in (200, 202):
        print(f"Deleted {kind} {name}", flush=True)
    elif status == 404:
        print(f"{kind} {name} was already deleted", flush=True)
    else:
        sys.exit(f"Could not delete {kind} {name}: HTTP {status}")


if __name__ == "__main__":
    config_map_name = os.environ["CONFIGMAP_NAME"]
    signing_secret = os.environ.get("SIGNING_SECRET", "")
    if sys.argv[1:] == ["create"]:
        labels = json.loads(os.environ["LABELS"])
        if signing_secret:
            ensure_signing_key(signing_secret, os.environ["SIGNING_KEY"], labels)
        certificate = tls_certificate(os.environ["TLS_SECRET"], os.environ["SERVICE_HOST"], labels)
        publish(config_map_name, certificate, labels)
    elif sys.argv[1:] == ["delete"]:
        delete("configmaps", "ConfigMap", config_map_name)
        delete("secrets", "Secret", os.environ["TLS_SECRET"])
        if signing_secret:
            delete("secrets", "Secret", signing_secret)
    else:
        sys.exit("usage: git_accelerator_secrets.py create|delete")
