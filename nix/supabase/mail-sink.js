// Append-only SMTP mailbox for the dev stack's outbound email: every message
// lands in a plain mbox file. No authentication, no TLS, loopback only.
// Given a directory and a port, it also serves the email templates over HTTP,
// the only way a self-hosted Auth reads them.

const fs = require("node:fs");
const http = require("node:http");
const net = require("node:net");
const path = require("node:path");

const [mbox, port, templates, templatesPort] = process.argv.slice(2);

if (templates) {
	http.createServer((req, res) => {
		const file = path.join(templates, path.basename(decodeURIComponent(req.url.split("?")[0])));
		fs.readFile(file, (err, body) => {
			res.writeHead(err ? 404 : 200, { "content-type": "text/html; charset=utf-8" });
			res.end(err ? "" : body);
		});
	}).listen(Number(templatesPort), "127.0.0.1", () => {
		console.log(`serving ${templates} on 127.0.0.1:${templatesPort}`);
	});
}

function deliver(text) {
	const to = /^to:\s*(.*)$/im.exec(text)?.[1] ?? "?";
	const subject = /^subject:\s*(.*)$/im.exec(text)?.[1] ?? "(no subject)";
	fs.appendFileSync(mbox, `From dev@eae.localhost ${new Date().toUTCString()}\n${text}\n\n`);
	console.log(`mail: to=${to} subject=${subject}`);
}

net.createServer((sock) => {
	sock.on("error", () => {});
	let buf = "";
	let inData = false;
	let msg = [];

	sock.write("220 local-mailbox\r\n");
	sock.on("data", (chunk) => {
		buf += chunk.toString();
		let nl;
		while ((nl = buf.indexOf("\n")) !== -1) {
			const line = buf.slice(0, nl).replace(/\r$/, "");
			buf = buf.slice(nl + 1);

			if (inData) {
				if (line === ".") {
					inData = false;
					deliver(msg.join("\n"));
					msg = [];
					sock.write("250 OK\r\n");
				} else {
					msg.push(line.startsWith("..") ? line.slice(1) : line);
				}
				continue;
			}

			const verb = line.split(" ")[0].toUpperCase();
			switch (verb) {
			case "DATA":
				inData = true;
				sock.write("354 End with .\r\n");
				break;
			case "QUIT":
				sock.write("221 bye\r\n");
				sock.end();
				break;
			case "EHLO":
			case "HELO":
				sock.write("250 local-mailbox\r\n");
				break;
			case "AUTH":
				sock.write("235 OK\r\n");
				break;
			case "MAIL":
			case "RCPT":
			case "RSET":
			case "NOOP":
				sock.write("250 OK\r\n");
				break;
			default:
				sock.write("502 unimplemented\r\n");
			}
		}
	});
}).listen(Number(port), "127.0.0.1", () => {
	console.log(`mail sink listening on 127.0.0.1:${port}, appending to ${mbox}`);
});
