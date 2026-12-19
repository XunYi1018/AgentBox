// Android 无障碍手机操控 MCP 桥接：
// 当原生层开启手机操控并将 bridge.json + relay.cjs 写入容器后，
// 自动向所有经 agent-host 启动且支持 MCP 的 Agent 注入 `phone` MCP 服务。
import { existsSync } from 'node:fs';
import { readFile } from 'node:fs/promises';

const DEFAULT_RELAY = '/opt/dsh-app/phone/relay.cjs';
const DEFAULT_CONFIG = '/var/lib/dsh-app/phone/bridge.json';

/** 返回可用的 Android 手机操控 stdio MCP 服务器列表（未启用或不在手机上返回空数组）。 */
export async function phoneMcpServers() {
  const relay = process.env.AGENTBOX_PHONE_RELAY?.trim() || DEFAULT_RELAY;
  const config = process.env.AGENTBOX_PHONE_BRIDGE_CONFIG?.trim() || DEFAULT_CONFIG;
  if (!existsSync(relay) || !existsSync(config)) return [];
  let data;
  try {
    data = JSON.parse(await readFile(config, 'utf8'));
  } catch {
    return [];
  }
  const hasEndpoint = (typeof data?.abstract === 'string' && data.abstract.length > 0)
    || (typeof data?.tcpPort === 'number' && data.tcpPort > 0);
  if (!hasEndpoint || typeof data?.token !== 'string' || !data.token) return [];
  return [{
    name: 'phone',
    command: process.execPath,
    args: [relay, config],
  }];
}

/** 合并多个异步 mcpServers 提供方。 */
export function combineMcpServers(...providers) {
  return async (cwd, key, backendId) => {
    const lists = await Promise.all(providers.map(fn => Promise.resolve(fn?.(cwd, key, backendId)).catch(() => [])));
    const seen = new Set();
    const out = [];
    for (const list of lists) {
      if (!Array.isArray(list)) continue;
      for (const item of list) {
        if (!item?.name || seen.has(item.name)) continue;
        seen.add(item.name);
        out.push(item);
      }
    }
    return out;
  };
}
