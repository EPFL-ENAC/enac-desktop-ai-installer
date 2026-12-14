<script setup lang="ts">
import { computed, ref } from 'vue'
import { useI18n } from 'vue-i18n'
import { useRouter } from 'vue-router'
import { EpflAlert, EpflButton } from '../../kit'
import type { Channel } from '../../lib/ipc'
import { useFlow } from '../../stores/flow'

const CHANNELS: Channel[] = ['stable', 'nightly']

const { t } = useI18n()
const router = useRouter()
const { state, channel, start } = useFlow()
const acceptUnverified = ref(false)
const blocked = computed(
  () =>
    state.value === 'running' ||
    (state.value === 'idle' && channel.value === 'nightly' && !acceptUnverified.value),
)

const begin = () => {
  if (state.value === 'idle') void start()
  router.push({ name: 'run' })
}
</script>

<template>
  <section>
    <h1>{{ t('welcome.title') }}</h1>
    <p class="lead">{{ t('welcome.intro') }}</p>
    <p class="lead">{{ t('welcome.credentials') }}</p>
    <fieldset class="channel" :disabled="state !== 'idle'">
      <legend class="epfl-label">{{ t('welcome.channel.label') }}</legend>
      <label v-for="option in CHANNELS" :key="option" class="epfl-check">
        <input v-model="channel" type="radio" name="channel" :value="option" />
        <span>{{ t(`welcome.channel.${option}`) }}</span>
      </label>
      <template v-if="channel === 'nightly'">
        <EpflAlert variant="danger">{{ t('welcome.channel.unverified') }}</EpflAlert>
        <label class="epfl-check">
          <input v-model="acceptUnverified" type="checkbox" />
          <span>{{ t('welcome.channel.acceptUnverified') }}</span>
        </label>
      </template>
    </fieldset>
    <div class="actions">
      <EpflButton :disabled="blocked" @click="begin">{{ t('welcome.start') }}</EpflButton>
    </div>
  </section>
</template>

<style scoped>
.lead {
  margin: 0 0 var(--space-2);
}

.channel {
  margin: var(--space-3) 0 0;
  padding: 0;
  border: 0;
}

.channel .epfl-alert {
  margin: var(--space-2) 0;
}

.actions {
  margin-top: var(--space-3);
}
</style>
