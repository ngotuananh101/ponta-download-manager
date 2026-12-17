<script setup>
import {nextTick, onMounted, onUnmounted, reactive, ref} from 'vue';

const {chromeApi} = defineProps({chromeApi: {type: Object, required: true}});
const intercept = reactive({enabled: false, ready: false, saving: false, error: ''});
const capture = reactive({enabled: false, ready: false, saving: false, error: ''});
const captureJustEnabled = ref(false);
const excludedSites = ref([]);
const syncPending = ref(false);
const exclusionSaving = ref(false);
const exclusionError = ref('');
const draft = ref('');
const siteInput = ref(null);
let active = true;
let exclusionsVersion = 0;

function send(message, done) {
  chromeApi.runtime.sendMessage(message, (reply) => {
    const error = chromeApi.runtime.lastError;
    if (active) done(error ? undefined : reply);
  });
}

function applySites(reply) {
  excludedSites.value = reply.excludedSites;
  syncPending.value = Boolean(reply.syncPending);
}

function onMessage(message) {
  if (message?.type !== 'exclusions.changed' || !Array.isArray(message.excludedSites)) return;
  exclusionsVersion++;
  applySites(message);
}

function saveToggle(event, setting, type) {
  const input = event.currentTarget;
  const enabled = input.checked;
  input.checked = setting.enabled;
  if (!setting.ready || setting.saving) return;
  const isCapture = setting === capture;
  setting.saving = true;
  setting.error = '';
  send({type, enabled}, (reply) => {
    setting.saving = false;
    if (!reply || reply.ok === false || (isCapture && typeof reply.enabled !== 'boolean')) {
      setting.error = 'This setting could not be saved. Try again.';
      return;
    }
    if (isCapture) {
      captureJustEnabled.value = reply.enabled && (captureJustEnabled.value || !setting.enabled);
    }
    setting.enabled = isCapture ? reply.enabled : enabled;
  });
}

function saveSite(action, site) {
  if (!site || !intercept.ready || exclusionSaving.value) return;
  exclusionSaving.value = true;
  const version = exclusionsVersion;
  send({type: 'intercept.exclusions.update', action, site}, async (reply) => {
    exclusionSaving.value = false;
    if (reply?.ok && Array.isArray(reply.excludedSites)) {
      if (version === exclusionsVersion) applySites(reply);
      if (action === 'add') draft.value = '';
      exclusionError.value = '';
    } else {
      exclusionError.value = reply?.code === 'invalid-site'
        ? 'Enter a valid domain, like example.com.' : 'Excluded sites could not be saved. Try again.';
    }
    await nextTick();
    siteInput.value?.focus();
  });
}

onMounted(() => {
  chromeApi.runtime.onMessage?.addListener(onMessage);
  const version = exclusionsVersion;
  send({type: 'intercept.get'}, (reply) => {
    if (!reply || reply.ok === false) {
      intercept.error = 'Settings could not be loaded.';
      return;
    }
    intercept.enabled = reply.enabled !== false;
    intercept.ready = true;
    if (version === exclusionsVersion) {
      applySites({...reply, excludedSites: Array.isArray(reply.excludedSites) ? reply.excludedSites : []});
    }
  });
  send({type: 'playlist.capture.status'}, (reply) => {
    if (typeof reply?.enabled !== 'boolean') {
      capture.error = 'Playlist detection settings could not be loaded.';
      return;
    }
    capture.enabled = reply.enabled;
    capture.ready = true;
  });
});

onUnmounted(() => {
  active = false;
  chromeApi.runtime.onMessage?.removeListener(onMessage);
});
</script>

<template>
  <main class="settings">
    <header class="intro">
      <div class="brand">
        <img :src="'./icons/icon48.png'" alt="" width="36" height="36">
        <div><strong>Ponta</strong><span class="eyebrow">Browser integration</span></div>
      </div>
      <h1>Extension settings</h1>
      <p class="muted">Choose what Ponta handles in this browser.</p>
    </header>

    <section class="panel" aria-labelledby="downloads-heading">
      <h2 id="downloads-heading">Downloads</h2>
      <div class="setting">
        <div>
          <label for="intercept">Intercept browser downloads</label>
          <p id="intercept-detail" class="muted">Send browser downloads to the Ponta desktop app.</p>
        </div>
        <input id="intercept" class="switch" type="checkbox" role="switch" :aria-checked="String(intercept.enabled)" aria-describedby="intercept-detail"
          :checked="intercept.enabled" :disabled="!intercept.ready || intercept.saving"
          @change="saveToggle($event, intercept, 'intercept.set')">
      </div>
      <p v-if="intercept.error" role="alert" class="error">{{ intercept.error }}</p>
      <output v-else-if="intercept.saving || !intercept.ready" class="muted">{{ intercept.saving ? 'Saving…' : 'Loading…' }}</output>
    </section>

    <section class="panel" aria-labelledby="capture-heading">
      <h2 id="capture-heading">Media detection</h2>
      <div class="setting">
        <div>
          <label for="playlist-capture">Detect stream playlists</label>
          <p id="capture-detail" class="muted">Show HLS and DASH streams in the toolbar popup.</p>
        </div>
        <input id="playlist-capture" class="switch" type="checkbox" role="switch" :aria-checked="String(capture.enabled)" aria-describedby="capture-detail"
          :checked="capture.enabled" :disabled="!capture.ready || capture.saving"
          @change="saveToggle($event, capture, 'playlist.capture.set')">
      </div>
      <p v-if="capture.error" role="alert" class="error">{{ capture.error }}</p>
      <output v-else-if="capture.saving || !capture.ready" class="muted">{{ capture.saving ? 'Saving…' : 'Loading…' }}</output>
      <output v-if="capture.enabled && captureJustEnabled && !capture.saving" id="playlist-hint" class="hint">
        Reload the page you want to detect stream playlists on.
      </output>
    </section>

    <section class="panel" aria-labelledby="excluded-heading">
      <h2 id="excluded-heading">Excluded sites</h2>
      <p class="muted">Downloads from these sites stay in your browser. Rules also cover subdomains.</p>
      <form @submit.prevent="saveSite('add', draft.trim())">
        <label for="excluded-site">Domain</label>
        <div class="site-entry">
          <input id="excluded-site" ref="siteInput" v-model="draft" class="field" type="text"
            placeholder="example.com" autocapitalize="off" :spellcheck="false"
            aria-describedby="excluded-status" :disabled="!intercept.ready || exclusionSaving">
          <button type="submit" class="button primary" :disabled="!intercept.ready || exclusionSaving || !draft.trim()">Add site</button>
        </div>
      </form>
      <p id="excluded-status" class="error" role="alert">{{ exclusionError }}</p>
      <output v-if="exclusionSaving" class="muted">Saving sites…</output>
      <output v-if="syncPending" id="excluded-sync" class="hint">Desktop sync pending. Local rules apply.</output>
      <ul v-if="excludedSites.length" id="excluded-list" class="sites">
        <li v-for="site in excludedSites" :key="site">
          <span>{{ site }}</span>
          <button type="button" class="button" :aria-label="`Remove ${site}`" :disabled="!intercept.ready || exclusionSaving"
            @click="saveSite('remove', site)">Remove</button>
        </li>
      </ul>
      <p v-else-if="intercept.ready" class="no-sites muted">No excluded sites.</p>
    </section>
  </main>
</template>

<style scoped>
.settings { width: min(100% - 32px, 680px); margin: clamp(24px, 7vh, 72px) auto; }
.intro { margin-bottom: 26px; }
.intro h1 { margin-top: 18px; font-size: clamp(26px, 5vw, 38px); letter-spacing: -.04em; line-height: 1.15; }
.intro p { margin-top: 7px; }
.panel { background: var(--surface); border: 1px solid var(--line); border-radius: var(--radius); padding: clamp(14px, 4vw, 22px); margin-top: 12px; }
.panel h2 { font-size: 17px; margin-bottom: 8px; letter-spacing: -.02em; }
.panel > p:not(:empty), .panel > output:not(:empty) { margin-top: 8px; }
.setting, .sites li { display: flex; gap: 14px; align-items: center; justify-content: space-between; }
.setting label, form label { font-weight: 650; }
.setting .muted { margin-top: 3px; }
.switch {
  appearance: none; flex: 0 0 auto; display: grid; align-items: center;
  width: 42px; height: 24px; border: 1px solid var(--line); border-radius: 20px;
  margin: 0; padding: 3px; background: var(--raised); cursor: pointer;
}
.switch::before { content: ''; width: 16px; height: 16px; background: var(--muted); border-radius: 50%; }
.switch:checked { background: var(--accent); border-color: var(--accent); }
.switch:checked::before { justify-self: end; background: var(--accent-ink); }
output { display: block; }
.hint { color: var(--accent); }
form { margin-top: 16px; }
.site-entry { display: flex; align-items: stretch; flex-wrap: wrap; gap: 8px; margin-top: 5px; }
.site-entry input { flex: 1 1 140px; }
.sites { list-style: none; margin: 14px 0 0; padding: 0; }
.sites li { padding: 8px 0; border-top: 1px solid var(--line); }
.sites li:last-child { padding-bottom: 0; }
.sites span { overflow-wrap: anywhere; min-width: 0; }
.no-sites { padding-top: 8px; }
</style>
