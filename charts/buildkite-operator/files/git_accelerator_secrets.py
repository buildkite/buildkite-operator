"""Create the Git Accelerator's TLS and signing Secrets, and publish its certificate.

create stores the self-signed TLS certificate git-accelerator init wrote to
TLS_DIR into TLS_SECRET unless it exists, generates a signing key into
SIGNING_SECRET when that is set and missing, and copies the certificate into
CONFIGMAP_NAME for runner Pods.
delete removes the ConfigMap, TLS_SECRET and SIGNING_SECRET when set.
"""

import base64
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


def generated_certificate():
    """Returns the PEM certificate and key git-accelerator init wrote to TLS_DIR."""
    tls_dir = os.environ["TLS_DIR"]
    with open(os.path.join(tls_dir, "cert.pem"), "rb") as certificate, \
            open(os.path.join(tls_dir, "key.pem"), "rb") as private_key:
        return certificate.read(), private_key.read()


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


def tls_certificate(name, labels):
    """Returns the TLS certificate, creating the Secret from TLS_DIR if it is missing."""
    data = get_secret(name)
    if data is None:
        certificate, private_key = generated_certificate()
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
        certificate = tls_certificate(os.environ["TLS_SECRET"], labels)
        publish(config_map_name, certificate, labels)
    elif sys.argv[1:] == ["delete"]:
        delete("configmaps", "ConfigMap", config_map_name)
        delete("secrets", "Secret", os.environ["TLS_SECRET"])
        if signing_secret:
            delete("secrets", "Secret", signing_secret)
    else:
        sys.exit("usage: git_accelerator_secrets.py create|delete")
