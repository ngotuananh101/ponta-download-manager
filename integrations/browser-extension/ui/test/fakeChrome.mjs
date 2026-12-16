import {nextTick} from 'vue';

export function fakeChrome({handlers = {}, tab = {url: 'https://example.test/video'}} = {}) {
  const messages = [];
  const listeners = new Set();
  const calls = {tabs: 0, options: 0};
  const chromeApi = {
    tabs: {query(_options, reply) { calls.tabs++; reply(tab ? [tab] : []); }},
    runtime: {
      onMessage: {
        addListener: (listener) => listeners.add(listener),
        removeListener: (listener) => listeners.delete(listener),
      },
      sendMessage(message, reply = () => {}) {
        messages.push(message);
        handlers[message.type]?.(reply, message);
      },
      openOptionsPage(reply) { calls.options++; reply?.(); },
    },
  };
  return {chromeApi, messages, calls, listeners, emit(message) {
    for (const listener of listeners) listener(message);
  }};
}

export async function settle() {
  await Promise.resolve();
  await nextTick();
}
