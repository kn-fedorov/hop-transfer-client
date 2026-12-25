"""Real servers for the tests: SFTP, FTP, FTPS, WebDAV (HTTP and HTTPS) and S3.

Usage: servers.py <folder>. Everything answers this computer only, on free
ports, printed as one line of JSON. Stops when its standard input closes, so
it never outlives the tests. The credentials are throwaway test values.
"""
import asyncio, datetime, errno, ipaddress, json, logging, os, socket, sys, threading, warnings

warnings.filterwarnings("ignore")
logging.disable(logging.CRITICAL)

import asyncssh
from botocore.auth import S3SigV4Auth
from botocore.awsrequest import AWSRequest
from botocore.credentials import Credentials
from cheroot import wsgi
from cheroot.ssl.builtin import BuiltinSSLAdapter
from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from pyftpdlib.authorizers import DummyAuthorizer
from pyftpdlib.handlers import FTPHandler, TLS_FTPHandler
from pyftpdlib.ioloop import IOLoop
from pyftpdlib.servers import FTPServer
from werkzeug.serving import WSGIRequestHandler, make_server
from wsgidav.wsgidav_app import WsgiDAVApp

HOME = sys.argv[1]
# scripts/test-wifi.sh: answer at this computer's network address, whatever it becomes,
# and not at 127.0.0.1, so that connections break when Wi-Fi goes.
WIFI = "HOP_TEST_WIFI" in os.environ
HOST = "0.0.0.0" if WIFI else "127.0.0.1"
USER, PASSWORD = "tester", "hop-test-pw"
ports = {}


def only_this_computer():
    """On a real network, hangs up on every other computer before a byte is read."""
    accept = socket.socket.accept

    def guarded(self):
        try:
            peer, address = accept(self)
            if address[0] == peer.getsockname()[0] and not address[0].startswith("127."):
                return peer, address
            peer.close()
        except socket.timeout:
            raise
        except OSError:
            pass  # gone again before it was answered
        # The one answer every server here takes as "nobody there after all".
        raise BlockingIOError(errno.EAGAIN, "nobody")

    socket.socket.accept = guarded

    # When Wi-Fi goes, hanging up fails too, and the WebDAV server would stop over that.
    shutdown = socket.socket.shutdown

    def calm(self, how):
        try:
            shutdown(self, how)
        except OSError as e:
            raise OSError(errno.ENOTCONN, "gone") from e

    socket.socket.shutdown = calm


if WIFI:
    only_this_computer()


def folder(name):
    path = os.path.join(HOME, name)
    os.makedirs(path, exist_ok=True)
    return path


def self_signed():
    """A certificate no computer trusts."""
    key = ec.generate_private_key(ec.SECP256R1())
    name = x509.Name([x509.NameAttribute(x509.NameOID.COMMON_NAME, "127.0.0.1")])
    now = datetime.datetime(2025, 1, 1)
    cert = (x509.CertificateBuilder().subject_name(name).issuer_name(name).public_key(key.public_key())
            .serial_number(1).not_valid_before(now).not_valid_after(now + datetime.timedelta(days=36500))
            .add_extension(x509.SubjectAlternativeName([x509.IPAddress(ipaddress.ip_address("127.0.0.1"))]), False)
            .sign(key, hashes.SHA256()))
    path = os.path.join(HOME, "tls.pem")
    with open(path, "wb") as f:
        f.write(key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8, serialization.NoEncryption()))
        f.write(cert.public_bytes(serialization.Encoding.PEM))
    return path


# SFTP. "hostile" signs in like "tester" but gets listings with nasty names.

class Ssh(asyncssh.SSHServer):
    def password_auth_supported(self):
        return True

    def validate_password(self, user, password):
        return user in (USER, "hostile") and password == PASSWORD


class HostileSftp(asyncssh.SFTPServer):
    async def scandir(self, path):
        for name in [b".", b"..", b"../../evil", b"/etc/evil", b"a\nb", b"..\\evil", b"fine.txt"]:
            yield asyncssh.SFTPName(name, attrs=asyncssh.SFTPAttrs(permissions=0o100644, size=4))


class Sftp(asyncssh.SFTPServer):
    def readlink(self, path):
        """What the link says, like other servers. asyncssh looks a relative one up from the wrong folder."""
        return os.readlink(self.map_path(path))


def sftp_for(channel):
    if channel.get_extra_info("username") == "hostile":
        return HostileSftp(channel, chroot=folder("hostile"))
    return Sftp(channel, chroot=folder("sftp"))


async def sftp():
    folder("sftp")  # there from the start: tests put files in it
    authorized = os.path.join(HOME, "authorized_keys")
    server = await asyncssh.listen(
        HOST, 0, server_factory=Ssh, sftp_factory=sftp_for,
        server_host_keys=[asyncssh.generate_private_key("ssh-ed25519")],
        authorized_client_keys=authorized if os.path.exists(authorized) else None)
    return server.sockets[0].getsockname()[1]


def ftp(base, **extra):
    users = DummyAuthorizer()
    users.add_user(USER, PASSWORD, folder("ftp"), perm="elradfmwMT")
    handler = type("Handler", (base,), dict(authorizer=users, **extra))
    # Not the threaded server: it sometimes sends its greeting twice.
    server = FTPServer((HOST, 0), handler, ioloop=IOLoop())
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server.socket.getsockname()[1]


def dav(certificate=None):
    app = WsgiDAVApp({
        "provider_mapping": {"/dav": folder("dav")},
        "http_authenticator": {"domain_controller": None, "accept_basic": True, "accept_digest": False, "default_to_digest": False},
        "simple_dc": {"user_mapping": {"*": {USER: {"password": PASSWORD}}}},
        "verbose": 0,
    })
    server = wsgi.Server((HOST, 0), app, numthreads=32, request_queue_size=128)
    if certificate:
        server.ssl_adapter = BuiltinSSLAdapter(certificate, certificate)
    server.prepare()
    threading.Thread(target=server.serve, daemon=True).start()
    return server.bind_addr[1]


# S3: moto keeps the files but accepts any signature, so each request's
# signature is worked out again here with Amazon's own library.

class CheckSignature:
    def __init__(self, app):
        self.app = app

    def __call__(self, env, start):
        if not self.signed(env):
            body = b"<Error><Code>SignatureDoesNotMatch</Code><Message>The signature does not match.</Message></Error>"
            start("403 Forbidden", [("Content-Type", "application/xml"), ("Content-Length", str(len(body))), ("Connection", "close")])
            return [body]
        return self.app(env, start)

    @staticmethod
    def signed(env):
        try:
            fields = dict(p.strip().split("=", 1) for p in env["HTTP_AUTHORIZATION"].split(" ", 1)[1].split(","))
            _, day, region, _, _ = fields["Credential"].split("/")
            headers = {}
            for name in fields["SignedHeaders"].split(";"):
                key = name.upper().replace("-", "_")
                headers[name] = env.get("HTTP_" + key, env.get(key))
            raw = env.get("RAW_URI") or env["REQUEST_URI"]
            request = AWSRequest(method=env["REQUEST_METHOD"], url="http://" + env["HTTP_HOST"] + raw, headers=headers)
            request.context["timestamp"] = env["HTTP_X_AMZ_DATE"]
            auth = S3SigV4Auth(Credentials(USER, PASSWORD), "s3", region)
            text = auth.string_to_sign(request, auth.canonical_request(request))
            return fields["Credential"].startswith(USER + "/") and auth.signature(text, request) == fields["Signature"]
        except Exception:
            return False


def s3():
    os.environ.update(AWS_ACCESS_KEY_ID="x", AWS_SECRET_ACCESS_KEY="x")
    from moto.server import DomainDispatcherApplication, create_backend_app
    import boto3

    class Http11(WSGIRequestHandler):
        protocol_version = "HTTP/1.1"

    app = DomainDispatcherApplication(create_backend_app)
    server = make_server(HOST, 0, CheckSignature(app), threaded=True, request_handler=Http11)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    port = server.server_port
    boto3.client("s3", endpoint_url=f"http://{HOST}:{port}", region_name="eu-west-1",
                 aws_access_key_id=USER, aws_secret_access_key=PASSWORD).create_bucket(
        Bucket="bucket", CreateBucketConfiguration={"LocationConstraint": "eu-west-1"})
    return port


async def main():
    cert = self_signed()
    ports.update(sftp=await sftp(), ftp=ftp(FTPHandler), dav=dav(), davs=dav(cert),
                 s3=0 if WIFI else s3(),
                 ftps=ftp(TLS_FTPHandler, certfile=cert, tls_control_required=True, tls_data_required=True))
    print(json.dumps(ports), flush=True)
    await asyncio.get_running_loop().run_in_executor(None, sys.stdin.read)
    os._exit(0)


asyncio.run(main())
