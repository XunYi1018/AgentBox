// AgentBox 本地 OpenAI 兼容 LLM 桥接层：
// 路由前缀：/dsh-go/v1/compat/v1/*
// 供「酒馆 (Tavern)」与「伙伴小屋 (Companion)」直接调用容器内已安装且已登录的任意 Agent
// （Antigravity / MiniMax Code / DSH / Pi / Claude / Codex），无需额外 DeepSeek API Key。
import { randomUUID } from 'node:crypto';
import { tmpdir } from 'node:os';

export const COMPAT_PREFIX = '/dsh-go/v1/compat/v1';

const AGENT_PREFIX = 'agent/';

function contentToText(content) {
  if (typeof content === 'string') return content;
  if (!Array.isArray(content)) return '';
  const parts = [];
  for (const part of content) {
    if (!part) continue;
    if (typeof part === 'string') parts.push(part);
    else if (part.type === 'text' && typeof part.text === 'string') parts.push(part.text);
    else if (part.type === 'image_url') parts.push('[图片]');
  }
  return parts.join('\n');
}

/** 将 OpenAI Chat Completions messages 折叠为干净的纯文本对话提示词，避免代码工具侧效应。 */
function formatMessagesPrompt(messages) {
  if (!Array.isArray(messages) || messages.length === 0) return '你好';
  const systemParts = [];
  const dialogParts = [];
  for (const msg of messages) {
    if (!msg || typeof msg !== 'object') continue;
    const role = String(msg.role || 'user').toLowerCase();
    const text = contentToText(msg.content).trim();
    if (!text) continue;
    if (role === 'system' || role === 'developer') {
      systemParts.push(text);
    } else if (role === 'assistant') {
      dialogParts.push(`Assistant:\n${text}`);
    } else if (role === 'tool') {
      dialogParts.push(`ToolResult:\n${text}`);
    } else {
      dialogParts.push(`User:\n${text}`);
    }
  }
  const sections = [
    '[模式说明] 你现在正作为纯文本对话/角色扮演模型工作。请严格依据下方系统设定与对话上下文，直接输出自然回复正文；不要调用任何代码/终端/文件工具，也不要提及你是编程助手。',
  ];
  if (systemParts.length > 0) {
    sections.push(`[系统设定]\n${systemParts.join('\n\n')}`);
  }
  if (dialogParts.length > 0) {
    sections.push(`[对话历史]\n${dialogParts.join('\n\n')}`);
  }
  sections.push('请继续作为 Assistant 输出下一条回复（仅输出回复正文，不要加 "Assistant:" 前缀）：');
  return sections.join('\n\n');
}

function extractAssistantText(event) {
  if (!event || typeof event !== 'object') return '';
  if (event.type === 'assistant.delta') {
    if (event.delta?.kind === 'text' && typeof event.delta.text === 'string') return event.delta.text;
    if (typeof event.text === 'string') return event.text;
    if (typeof event.delta === 'string') return event.delta;
    if (event.block?.type === 'text' && typeof event.block.text === 'string') return event.block.text;
    return '';
  }
  if (event.type === 'assistant.message' && Array.isArray(event.blocks)) {
    return event.blocks
      .filter(b => b?.type === 'text' && typeof b.text === 'string')
      .map(b => b.text)
      .join('');
  }
  return '';
}

function writeSseChunk(res, payload) {
  if (res.writableEnded || res.destroyed) return;
  res.write(`data: ${JSON.stringify(payload)}\n\n`);
}

export function createCompatLlmRoutes({ getHub, send, readJson, error }) {
  async function resolveBackendId(hub, requestedModel) {
    const raw = String(requestedModel ?? '').trim();
    const explicit = raw.startsWith(AGENT_PREFIX) ? raw.slice(AGENT_PREFIX.length).trim() : '';
    if (explicit && explicit !== 'auto') return explicit;
    const snap = await hub.listSnapshot({ mode: 'fast' }).catch(() => null);
    // 自动选择严禁将酒馆/伙伴小屋角色扮演流量默认路由至 Antigravity OAuth（仅允许用户显式手动指定）。
    const list = (snap?.backends ?? []).filter(b => b.id !== 'acp:agy');
    const ready = list.find(b => b.installed && !b.signInMissing);
    if (ready) return ready.id;
    const installed = list.find(b => b.installed);
    if (installed) return installed.id;
    return 'acp:dsh';
  }

  return {
    async handle(req, res, pathname) {
      if (!pathname.startsWith(COMPAT_PREFIX)) return false;
      const sub = pathname.slice(COMPAT_PREFIX.length);
      const hub = getHub?.();
      if (!hub) {
        error(res, 503, 'unavailable', 'AgentHub 尚未就绪');
        return true;
      }

      // GET /dsh-go/v1/compat/v1/models
      if ((sub === '/models' || sub === '/models/') && req.method === 'GET') {
        try {
          const snap = await hub.listSnapshot({ mode: 'fast' });
          const now = Math.floor(Date.now() / 1000);
          const data = (snap?.backends ?? [])
            .filter(b => b.installed)
            .map(b => ({
              id: `${AGENT_PREFIX}${b.id}`,
              object: 'model',
              created: now,
              owned_by: 'agentbox',
              name: b.label || b.id,
              ready: !b.signInMissing,
            }));
          send(res, 200, { object: 'list', data });
        } catch (err) {
          error(res, 500, 'compat-models-error', err?.message || '获取容器 Agent 列表失败');
        }
        return true;
      }

      // POST /dsh-go/v1/compat/v1/chat/completions
      if ((sub === '/chat/completions' || sub === '/chat/completions/') && req.method === 'POST') {
        const body = await readJson(req, 2 * 1024 * 1024);
        const stream = body?.stream !== false;
        const modelRaw = String(body?.model ?? 'auto').trim() || 'auto';
        const prompt = formatMessagesPrompt(body?.messages);
        const completionId = `chatcmpl-${randomUUID().replace(/-/g, '').slice(0, 20)}`;
        const created = Math.floor(Date.now() / 1000);

        let backendId;
        let sessionKey = null;
        let detach = null;
        let timeout = null;
        let settleDone = null;
        let closedByClient = false;

        const cleanup = () => {
          if (timeout !== null) {
            clearTimeout(timeout);
            timeout = null;
          }
          settleDone?.(null);
          try { detach?.(); } catch {}
          detach = null;
          if (sessionKey) {
            const k = sessionKey;
            sessionKey = null;
            void hub.close(k).catch(() => {});
          }
        };

        res.once?.('close', () => {
          if (!res.writableEnded) {
            closedByClient = true;
            if (sessionKey) {
              try {
                const p = hub.cancel(sessionKey, 'user');
                if (p && typeof p.catch === 'function') p.catch(() => {});
              } catch {}
            }
            cleanup();
          }
        });

        try {
          backendId = await resolveBackendId(hub, modelRaw);
          if (closedByClient) return true;
          sessionKey = await hub.start({
            backendId,
            target: { kind: 'create', cwd: tmpdir() },
            locale: 'zh',
          });
          if (closedByClient) {
            cleanup();
            return true;
          }
        } catch (err) {
          if (!closedByClient && !res.headersSent) {
            error(res, 502, 'compat-start-failed', `无法启动容器 Agent (${backendId ?? modelRaw})：${err?.message ?? err}`);
          }
          return true;
        }

        if (stream) {
          res.writeHead(200, {
            'content-type': 'text/event-stream; charset=utf-8',
            'cache-control': 'no-cache, no-store',
            connection: 'keep-alive',
          });
        }

        let emittedLen = 0;
        let collected = '';
        let finished = false;

        const donePromise = new Promise((resolveDone, rejectDone) => {
          timeout = setTimeout(() => {
            if (!finished) {
              finished = true;
              timeout = null;
              rejectDone(new Error('容器 Agent 响应超时'));
            }
          }, 180_000);

          const settle = (err) => {
            if (finished) return;
            finished = true;
            if (timeout !== null) {
              clearTimeout(timeout);
              timeout = null;
            }
            if (err) rejectDone(err);
            else resolveDone();
          };
          settleDone = settle;

          const emitText = (chunkText) => {
            if (!chunkText || closedByClient) return;
            collected += chunkText;
            emittedLen += chunkText.length;
            if (stream) {
              writeSseChunk(res, {
                id: completionId,
                object: 'chat.completion.chunk',
                created,
                model: modelRaw,
                choices: [{ index: 0, delta: { role: 'assistant', content: chunkText }, finish_reason: null }],
              });
            }
          };

          const { detach: detachFn } = hub.attach(sessionKey, (msg) => {
            if (finished || closedByClient || !msg || typeof msg !== 'object') return;
            if (msg.op === 'closed') {
              if (emittedLen > 0) settle(null);
              else settle(new Error(typeof msg.reason === 'string' && msg.reason ? msg.reason : 'Agent 会话已关闭'));
              return;
            }
            const list = msg.op === 'events' && Array.isArray(msg.events)
              ? msg.events
              : (Array.isArray(msg) ? msg : [msg]);
            for (const ev of list) {
              if (!ev || typeof ev !== 'object') continue;
              // 自动拒绝工具权限弹窗，确保酒馆/伙伴小屋纯文本对话不会卡死等待审批
              if (ev.type === 'permission.request') {
                const reqId = ev.request?.requestId ?? ev.requestId;
                if (reqId) {
                  try {
                    hub.respondPermission(sessionKey, reqId, { kind: 'reject', message: 'Pure chat mode' });
                  } catch { /* ignore */ }
                }
                continue;
              }
              if (ev.type === 'assistant.delta') {
                const delta = extractAssistantText(ev);
                if (delta) emitText(delta);
              } else if (ev.type === 'assistant.message') {
                const full = extractAssistantText(ev);
                if (full && full.length > emittedLen) {
                  // 若该后端未发流式 delta（或只发了部分），补齐剩余正文
                  const remainder = full.startsWith(collected) ? full.slice(collected.length) : (emittedLen === 0 ? full : '');
                  if (remainder) emitText(remainder);
                }
              } else if (ev.type === 'turn.end') {
                const failed = ev.reason?.kind === 'failed' || ev.status === 'error';
                if (failed && emittedLen === 0) {
                  settle(new Error(ev.reason?.message || ev.reason?.detail || ev.error?.message || (typeof ev.reason === 'string' ? ev.reason : '') || 'Agent 回合失败'));
                } else {
                  settle(null);
                }
                return;
              } else if (ev.type === 'session.closed' || ev.type === 'session.error') {
                if (emittedLen > 0) settle(null);
                else settle(new Error(ev.error?.message || ev.message || 'Agent 会话异常关闭'));
                return;
              }
            }
          }) ?? {};
          detach = detachFn ?? null;
        });
        // Prevent unhandled rejections if hub.submit() throws before awaiting donePromise.
        donePromise.catch(() => {});

        try {
          const submitRes = await hub.submit(sessionKey, {
            clientMessageId: randomUUID(),
            text: prompt,
          });
          if (submitRes && submitRes.accepted === false) {
            throw new Error(submitRes.reason || '容器 Agent 拒绝接收请求');
          }
          await donePromise;
          if (!closedByClient) {
            if (stream) {
              writeSseChunk(res, {
                id: completionId,
                object: 'chat.completion.chunk',
                created,
                model: modelRaw,
                choices: [{ index: 0, delta: {}, finish_reason: 'stop' }],
              });
              if (!res.writableEnded) res.end('data: [DONE]\n\n');
            } else {
              send(res, 200, {
                id: completionId,
                object: 'chat.completion',
                created,
                model: modelRaw,
                choices: [
                  {
                    index: 0,
                    message: { role: 'assistant', content: collected },
                    finish_reason: 'stop',
                  },
                ],
              });
            }
          }
        } catch (err) {
          if (!closedByClient) {
            if (stream) {
              if (!res.writableEnded) {
                writeSseChunk(res, {
                  error: { message: String(err?.message ?? err), type: 'agentbox_compat_error' },
                });
                res.end('data: [DONE]\n\n');
              }
            } else if (!res.headersSent) {
              error(res, 502, 'compat-error', String(err?.message ?? err));
            }
          }
        } finally {
          cleanup();
        }
        return true;
      }

      error(res, 404, 'not-found', `unknown compat route: ${sub}`);
      return true;
    },
  };
}
