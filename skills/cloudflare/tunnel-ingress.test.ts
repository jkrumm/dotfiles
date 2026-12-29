import { afterAll, beforeEach, describe, expect, test } from "bun:test";

const script = new URL("./tunnel-ingress.py", import.meta.url).pathname;

const filled = {
  success: true,
  result: {
    version: 7,
    config: {
      "warp-routing": { enabled: false },
      ingress: [
        { hostname: "example.com", service: "https://traefik:443", originRequest: { noTLSVerify: true } },
        { hostname: "second-zone.test", service: "https://traefik:443", originRequest: { noTLSVerify: true } },
        { hostname: "*.example.com", service: "https://traefik:443", originRequest: { noTLSVerify: true } },
        { service: "http_status:404" },
      ],
    },
  },
};
const failed = { success: false, errors: [{ code: 10000, message: "Authentication error" }], result: null };

let answer: { status: number; body: unknown };
let puts: any[] = [];
const server = Bun.serve({
  port: 0,
  async fetch(request) {
    if (request.method === "GET") return Response.json(answer.body, { status: answer.status });
    puts.push(await request.json());
    return Response.json({ success: true, result: { version: 8 } });
  },
});
afterAll(() => server.stop(true));
beforeEach(() => {
  answer = { status: 200, body: filled };
  puts = [];
});

async function run(...args: string[]) {
  const child = Bun.spawn(["python3", script, ...args], {
    env: {
      PATH: process.env.PATH!,
      CLOUDFLARE_API_BASE: `http://127.0.0.1:${server.port}`,
      CLOUDFLARE_MANAGE_TOKEN: "test",
      CLOUDFLARE_ACCOUNT_ID: "account",
      CLOUDFLARE_TUNNEL_ID: "tunnel",
    },
    stdout: "pipe",
    stderr: "pipe",
  });
  const [out, err, code] = await Promise.all([new Response(child.stdout).text(), new Response(child.stderr).text(), child.exited]);
  return { code, out, err };
}

describe("insert", () => {
  test("adds one host before the catch-all and keeps everything else", async () => {
    expect((await run("insert", "new.test", "https://traefik:443")).code).toBe(0);
    const before = filled.result.config.ingress;
    expect(puts).toEqual([
      {
        config: {
          "warp-routing": { enabled: false },
          ingress: [
            ...before.slice(0, -1),
            { hostname: "new.test", service: "https://traefik:443", originRequest: { noTLSVerify: true } },
            before.at(-1),
          ],
        },
      },
    ]);
  });

  test("an http service gets no originRequest", async () => {
    await run("insert", "new.test", "http://caddy:80");
    expect(puts[0].config.ingress.at(-2)).toEqual({ hostname: "new.test", service: "http://caddy:80" });
  });

  test("a listed host is not PUT again", async () => {
    expect((await run("insert", "example.com", "https://traefik:443")).code).toBe(0);
    expect(puts).toEqual([]);
  });

  test.each([
    ["a refused GET", 200, failed],
    ["an HTTP error", 403, failed],
    ["a list without a catch-all", 200, { success: true, result: { config: { ingress: [{ hostname: "example.com", service: "http://a:1" }] } } }],
    ["an empty tunnel", 200, { success: true, result: { config: null } }],
  ])("PUTs nothing on %s", async (_, status, body) => {
    answer = { status, body };
    expect((await run("insert", "new.test", "http://caddy:80")).code).not.toBe(0);
    expect(puts).toEqual([]);
  });
});

describe("remove", () => {
  test("drops the one entry of a listed host and keeps everything else", async () => {
    expect((await run("remove", "second-zone.test")).code).toBe(0);
    const before = filled.result.config.ingress;
    expect(puts).toEqual([
      { config: { "warp-routing": { enabled: false }, ingress: before.filter((e) => e.hostname !== "second-zone.test") } },
    ]);
    expect(puts[0].config.ingress.at(-1)).toEqual({ service: "http_status:404" });
  });

  test("a host that is not listed PUTs nothing", async () => {
    const result = await run("remove", "new.test");
    expect(result.code).toBe(0);
    expect(result.out).toContain("not listed");
    expect(puts).toEqual([]);
  });

  const listing = (...ingress: object[]) => ({ success: true, result: { config: { ingress } } });
  const one = { hostname: "example.com", service: "http://a:1" };

  test.each([
    ["a refused GET", 200, failed],
    ["an HTTP error", 403, failed],
    ["a list without a catch-all", 200, listing(one)],
    ["a host listed twice", 200, listing(one, { ...one, path: "/api" }, { service: "http_status:404" })],
  ])("PUTs nothing on %s", async (_, status, body) => {
    answer = { status, body };
    expect((await run("remove", "example.com")).code).not.toBe(0);
    expect(puts).toEqual([]);
  });

  test("a service argument is refused", async () => {
    expect((await run("remove", "example.com", "http://a:1")).code).not.toBe(0);
    expect(puts).toEqual([]);
  });
});

describe("init", () => {
  test("writes the first list of an empty tunnel", async () => {
    answer = { status: 200, body: { success: true, result: { config: null } } };
    expect((await run("init", "*.example.com", "https://traefik:443")).code).toBe(0);
    expect(puts).toEqual([
      {
        config: {
          ingress: [
            { hostname: "*.example.com", service: "https://traefik:443", originRequest: { noTLSVerify: true } },
            { service: "http_status:404" },
          ],
        },
      },
    ]);
  });

  test.each([
    ["a refused GET", 200, failed],
    ["an HTTP error", 500, failed],
    ["a filled list", 200, filled],
  ])("PUTs nothing on %s", async (_, status, body) => {
    answer = { status, body };
    expect((await run("init", "new.test", "http://caddy:80")).code).not.toBe(0);
    expect(puts).toEqual([]);
  });
});
