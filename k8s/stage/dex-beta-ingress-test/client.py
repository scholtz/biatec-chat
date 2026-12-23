"""HTTPS requests the way an ingress on another cluster makes them, for run.sh: the TLS name (SNI) and the Host header are independent.

  client.py get  <port> <sni or -> <path> [method] [header: value]...   the first line of the body; the certificate is NOT checked
  client.py cert <port> <sni> <chain.pem>                                "same" when the served certificate is the first one of the file
  client.py sse  <port> <sni or -> <path>                                "<events> <milliseconds between the first and the last>"
"""
import http.client, socket, ssl, sys, time

sys.stdout.reconfigure(newline="\n")  # a native python on Windows would print CRLF, which bash keeps
HOST = "beta.dex.biatec.io"
command, port, sni, target, *rest = sys.argv[1:]
context = ssl.create_default_context()
context.check_hostname = False
context.verify_mode = ssl.CERT_NONE


def connect():
    raw = socket.create_connection(("127.0.0.1", int(port)), timeout=20)
    connection = http.client.HTTPConnection("127.0.0.1", int(port), timeout=20)
    connection.sock = context.wrap_socket(raw, server_hostname=None if sni == "-" else sni)
    return connection


try:
    conn = connect()
    if command == "cert":
        expected = ssl.PEM_cert_to_DER_cert(open(target).read().split("-----END CERTIFICATE-----")[0] + "-----END CERTIFICATE-----\n")
        print("same" if conn.sock.getpeercert(binary_form=True) == expected else "other")
    elif command == "get":
        method = rest[0] if rest else "GET"
        headers = {"Host": HOST} | dict(h.split(": ", 1) for h in rest[1:])
        conn.request(method, target, body=b"{}" if method == "POST" else None, headers=headers)
        print(conn.getresponse().read().decode().split("\n")[0])
    elif command == "sse":
        stamps = []
        conn.request("GET", target, headers={"Host": HOST})
        resp = conn.getresponse()
        while line := resp.readline():  # decodes the chunked body and returns b"" at its end
            if line.strip():
                stamps.append(time.monotonic())
        print(len(stamps), int((stamps[-1] - stamps[0]) * 1000) if stamps else 0)
    else:
        sys.exit(__doc__)
except (OSError, http.client.HTTPException) as e:  # a failed request is a FAIL line of run.sh, not a silent exit
    print("request failed:", e)
