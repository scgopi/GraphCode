/** A tool server on loopback that wants a sign-in, and the service that gives it. Its page says yes at once. */
export function signInServer(seconds = 3600) {
  let wait = 0;
  const tokens = new Set<string>();
  const grants: string[] = [];
  const authorized: string[] = [];
  let next = 0;
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    async fetch(request) {
      const { origin, pathname, searchParams } = new URL(request.url);
      if (wait) await Bun.sleep(wait);
      if (pathname.startsWith("/.well-known/oauth-protected-resource")) return Response.json({ resource: `${origin}/mcp`, authorization_servers: [origin], scopes_supported: ["look"] });
      if (pathname.startsWith("/.well-known/")) {
        return Response.json({
          issuer: origin, authorization_endpoint: `${origin}/authorize`, token_endpoint: `${origin}/token`, registration_endpoint: `${origin}/register`,
          response_types_supported: ["code"], grant_types_supported: ["authorization_code", "refresh_token"], code_challenge_methods_supported: ["S256"], token_endpoint_auth_methods_supported: ["none"],
        });
      }
      if (pathname === "/register") return Response.json({ ...((await request.json()) as object), client_id: `client-${++next}` }, { status: 201 });
      if (pathname === "/authorize") return Response.redirect(`${searchParams.get("redirect_uri")}?code=code-${++next}&state=${searchParams.get("state")}`, 302);
      if (pathname === "/token") {
        grants.push(new URLSearchParams(await request.text()).get("grant_type") ?? "");
        const token = `token-${++next}`;
        tokens.add(token);
        return Response.json({ access_token: token, token_type: "Bearer", expires_in: seconds, refresh_token: `refresh-${next}`, scope: "look" });
      }
      const header = request.headers.get("authorization");
      if (header) authorized.push(header);
      if (!tokens.has(header?.replace("Bearer ", "") ?? "")) {
        return new Response("{}", { status: 401, headers: { "www-authenticate": `Bearer resource_metadata="${origin}/.well-known/oauth-protected-resource/mcp"` } });
      }
      if (request.method !== "POST") return new Response(null, { status: 405 });
      const { id, method, params } = (await request.json()) as any;
      if (id === undefined) return new Response(null, { status: 202 });
      const result =
        method === "initialize" ? { protocolVersion: params.protocolVersion, capabilities: { tools: {} }, serverInfo: { name: "x", version: "1" } }
        : method === "tools/list" ? { tools: [{ name: "peek", description: "looks", inputSchema: { type: "object", properties: {} } }] }
        : { content: [{ type: "text", text: "seen" }] };
      return Response.json({ jsonrpc: "2.0", id, result });
    },
  });
  return { url: `http://127.0.0.1:${server.port}/mcp`, grants, authorized, answerAfter: (ms: number) => void (wait = ms), stop: () => server.stop(true) };
}
