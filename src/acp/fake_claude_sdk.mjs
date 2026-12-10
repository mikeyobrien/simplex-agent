export function query({ prompt, options }) {
  const proxy = ['HTTPS_PROXY', 'NODE_EXTRA_CA_CERTS'].filter((key) => options.env[key]).join(',');
  let turns = 0;
  async function* messages() {
    yield { type: 'system', subtype: 'init', permissionMode: options.permissionMode, tools: [], mcp_servers: [], plugins: [], skills: [] };
    for await (const input of prompt) {
      turns += 1;
      const content = input.message.content;
      const text = content === 'report proxy env' ? proxy : `claude turn ${turns}: ${content}`;
      yield { type: 'assistant', parent_tool_use_id: null, message: { content: [{ type: 'text', text }] } };
      yield { type: 'result', subtype: 'success', is_error: false, result: text };
    }
  }
  const stream = messages();
  return {
    [Symbol.asyncIterator]: () => stream,
    initializationResult: async () => ({ hook_on_failure_supported: true, hooks_applied: true }),
    setModel: async () => {},
    interrupt: async () => ({}),
    close: () => { void stream.return(); },
  };
}
