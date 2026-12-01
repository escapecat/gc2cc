import http from "node:http";

const server = http.createServer((request, response) => {
  response.writeHead(request.url === "/v1/models" ? 200 : 404, {
    "content-type": "application/json",
  });
  response.end(JSON.stringify({ data: [{ id: "loopback-fixture" }] }));
});
server.listen(0, "127.0.0.1", () => {
  process.stdout.write(`${server.address().port}\n`);
});
