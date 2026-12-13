import { readFile, stat } from 'node:fs/promises';
import http from 'node:http';
import { BlockList, isIP } from 'node:net';
import { endianness } from 'node:os';
import { z } from 'zod';

const socketPath = process.env.FOVEO_TAILSCALE_SOCKET || '/var/run/tailscale/tailscaled.sock';
const ipv4Peers = new BlockList();
const ipv6Peers = new BlockList();
ipv4Peers.addSubnet('100.64.0.0', 10);
ipv6Peers.addSubnet('fd7a:115c:a1e0::', 48, 'ipv6');

const routes = z.object({
  TCP: z.record(z.string(), z.object({
    HTTPS: z.boolean().optional(), TCPForward: z.string().optional(),
  })).optional(),
  Web: z.record(z.string(), z.object({
    Handlers: z.record(z.string(), z.object({ Proxy: z.string().optional() })),
  })).optional(),
  AllowFunnel: z.record(z.string(), z.boolean()).optional(),
});
const serve = routes.extend({ Foreground: z.record(z.string(), routes).optional() });
const status = z.object({
  BackendState: z.literal('Running').optional(),
  Self: z.object({ DNSName: z.string(), UserID: z.number().int().positive() }),
});
const whois = z.object({
  Node: z.object({
    Name: z.string().regex(/^[a-z0-9-]+\./i), ComputedName: z.string().optional(), HostName: z.string().optional(),
    ShareeNode: z.literal(false).optional(),
    Hostinfo: z.object({ ShareeNode: z.literal(false).optional(), Hostname: z.string().optional() }).optional(),
    Tags: z.array(z.string()).max(0).optional(),
  }),
  UserProfile: z.object({ LoginName: z.string().trim().min(1) }),
});

function localApi(path: string, signal: AbortSignal): Promise<unknown> {
  return new Promise((resolve, reject) => {
    const request = http.request({
      socketPath, path: '/localapi/v0/' + path, headers: { Host: 'local-tailscaled.sock' }, signal,
    }, response => {
      const chunks: Buffer[] = [];
      let size = 0;
      response.on('error', reject);
      response.on('data', (chunk: Buffer) => {
        size += chunk.length;
        if (size > 4 * 1024 * 1024) response.destroy(new Error('LocalAPI response too large'));
        else chunks.push(chunk);
      });
      response.on('end', () => {
        try {
          if (response.statusCode !== 200) throw new Error('LocalAPI unavailable');
          resolve(JSON.parse(Buffer.concat(chunks).toString()));
        } catch (error) {
          reject(error);
        }
      });
    });
    request.on('error', reject);
    request.end();
  });
}

function dnsName(value: string) {
  return value.toLowerCase().replace(/\.$/, '');
}

function tailnet(name: string) {
  const [, ...suffix] = dnsName(name).split('.');
  return suffix.join('.');
}

// Serve overwrites the forwarded headers. Bind them to the actual HTTPS listener,
// including its external port, even when several listeners proxy the same bridge.
async function listener(req: http.IncomingMessage, port: number, signal: AbortSignal) {
  if (process.platform !== 'linux' || req.headers['tailscale-funnel-request'] !== undefined) return null;
  const [config, { Self }] = await Promise.all([
    localApi('serve-config', signal).then(value => serve.parse(value)),
    localApi('status?peers=false', signal).then(value => status.parse(value)),
  ]);
  const host = dnsName(Self.DNSName);
  if (!/^[a-z0-9-]+(?:\.[a-z0-9-]+)+$/.test(host)) return null;
  const forwarded = req.headers['x-forwarded-host'];
  const listeners = [config, ...Object.values(config.Foreground ?? {})];
  // A raw TCP forward to this port bypasses Serve's HTTP identity handling.
  if (listeners.some(listener => Object.values(listener.TCP ?? {}).some(
    tcp => tcp.TCPForward?.endsWith(':' + port),
  ))) return null;

  for (const listener of listeners) {
    for (const [authority, web] of Object.entries(listener.Web ?? {})) {
      const [name, httpsPort] = authority.split(':');
      if (name !== host || authority !== host + ':' + httpsPort || !listener.TCP?.[httpsPort]?.HTTPS ||
          listeners.some(entry => entry.AllowFunnel?.[authority])) continue;
      const external = httpsPort === '443' ? host : authority;
      if (forwarded !== undefined && forwarded !== external && forwarded !== authority) continue;
      for (const [mount, handler] of Object.entries(web.Handlers)) {
        if (!mount.startsWith('/') || !handler.Proxy) continue;
        const proxy = handler.Proxy.replace(/\/$/, '');
        if (proxy === 'http://127.0.0.1:' + port || proxy === 'http://localhost:' + port) {
          return { url: 'https://' + external + mount.replace(/\/$/, ''), suffix: tailnet(host) };
        }
      }
    }
  }
  return null;
}

export async function offersTailscalePair(req: http.IncomingMessage, port: number) {
  // Local CLI probes have a 1.5 s deadline even when tailscaled hangs.
  return Boolean(await listener(req, port, AbortSignal.timeout(900)).catch(() => null));
}

// WhoIs identifies a tailnet address, not the process on the loopback connection.
// Check the connecting side's kernel UID against the owner of the LocalAPI socket.
// Only trust that account (normally root), never other local users or proxies.
async function fromProxy(req: http.IncomingMessage, signal: AbortSignal) {
  const { remoteAddress, remotePort, localAddress, localPort } = req.socket;
  if (!remotePort || !localPort || localAddress !== remoteAddress ||
      (remoteAddress !== '127.0.0.1' && remoteAddress !== '::1')) return false;
  const ipv6 = remoteAddress === '::1';
  const address = Buffer.alloc(ipv6 ? 16 : 4);
  if (!ipv6) address[0] = 127;
  address[address.length - 1] = 1;
  if (endianness() === 'LE') address.swap32();
  const endpoint = (port: number) => address.toString('hex').toUpperCase() + ':' +
    port.toString(16).toUpperCase().padStart(4, '0');
  const source = endpoint(remotePort);
  const target = endpoint(localPort);
  const [owner, table] = await Promise.all([
    stat(socketPath), readFile(ipv6 ? '/proc/net/tcp6' : '/proc/net/tcp', { encoding: 'utf8', signal }),
  ]);
  return owner.isSocket() && table.split('\n').some(line => {
    if (!line.includes(source)) return false;
    const fields = line.trim().split(/\s+/);
    return fields[1] === source && fields[2] === target && fields[3] === '01' && fields[7] === String(owner.uid);
  });
}

function cleanLabel(value?: string) {
  return value?.replace(/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/gu, ' ').trim().slice(0, 80);
}

export async function verifyTailscale(req: http.IncomingMessage, port: number, label?: string) {
  const login = req.headers['tailscale-user-login'];
  const ip = req.headers['x-forwarded-for'];
  if (typeof login !== 'string' || !login || typeof ip !== 'string' ||
      !req.headers['x-forwarded-host'] || req.headers['x-forwarded-proto'] !== 'https') return null;
  // Serve sets exactly one address. Reject chains and duplicate headers.
  const family = isIP(ip);
  if (!family || ip.includes('%')) return null;
  if (family === 4 ? !ipv4Peers.check(ip) : !ipv6Peers.check(ip, 'ipv6')) return null;
  const trusted = process.env.FOVEO_TRUST_TAILSCALE_LOGIN;
  if (trusted !== undefined && trusted.trim().toLowerCase() !== login.toLowerCase()) return null;

  const signal = AbortSignal.timeout(1500);
  try {
    if (!await fromProxy(req, signal)) return null;
    const addr = family === 6 ? '[' + ip + ']:0' : ip + ':0';
    const [route, { Node, UserProfile }] = await Promise.all([
      listener(req, port, signal),
      localApi('whois?addr=' + encodeURIComponent(addr), signal).then(value => whois.parse(value)),
    ]);
    if (!route || tailnet(Node.Name) !== route.suffix ||
        UserProfile.LoginName.toLowerCase() !== login.toLowerCase()) return null;
    return {
      url: route.url,
      label: cleanLabel(label) || cleanLabel(Node.ComputedName) || cleanLabel(Node.HostName) ||
        cleanLabel(Node.Hostinfo?.Hostname) || 'Tailscale device',
    };
  } catch {
    return null;
  }
}
