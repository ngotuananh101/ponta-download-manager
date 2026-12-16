<script setup>
defineProps({state: {type: Object, required: true}});
defineEmits(['download']);

const labels = {idle: 'Download', sending: 'Sending…', sent: 'Sent', failed: 'Failed', unconfirmed: 'Not confirmed'};
</script>

<template>
  <button type="button" class="button download" :class="[state.download, {primary: state.download === 'idle'}]"
    :disabled="state.download !== 'idle' && state.download !== 'failed'" :title="state.detail"
    @click="$emit('download')">
    <svg v-if="state.download === 'idle'" viewBox="0 0 16 16" width="16" height="16" fill="none"
      stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
      <path d="M8 2.5v7m-3-3 3 3 3-3M3 11v2.5h10V11"/>
    </svg>
    {{ labels[state.download] }}
  </button>
</template>

<style scoped>
.download { display: inline-flex; gap: 6px; align-items: center; justify-content: center; margin-left: auto; }
.sent { color: var(--good); }
.failed { color: var(--bad); }
.unconfirmed { color: var(--warn); }
</style>
