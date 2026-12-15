<script setup lang="ts">
import { computed } from 'vue'

const props = defineProps<{ label: string; value: number | null; total?: number | null }>()
const percent = computed(() => {
  if (props.value == null) return null
  if (props.total === undefined) return props.value
  return props.total ? 100 * props.value / props.total : null
})
function size(mib: number) {
  if (mib >= 1024 ** 2) return (mib / 1024 ** 2).toFixed(1) + ' TiB'
  return mib < 1024 ? mib.toFixed(1) + ' MiB' : (mib / 1024).toFixed(1) + ' GiB'
}
</script>

<template>
  <div class="mt-4">
    <div class="mb-2 flex flex-wrap items-baseline justify-between gap-1 text-sm">
      <span class="text-gray-600 dark:text-gray-300">{{ label }}</span>
      <span v-if="percent == null">取得不可</span>
      <b v-else>{{ percent.toFixed(1) }}%</b>
    </div>
    <div class="h-2 overflow-hidden rounded-full bg-slate-100 dark:bg-slate-700" role="meter"
      :aria-label="label" :aria-valuenow="percent ?? undefined" aria-valuemin="0" aria-valuemax="100">
      <div v-if="percent != null" class="h-full rounded-full" :class="total ? 'bg-indigo-500' : 'bg-teal-500'"
        :style="{ width: Math.min(100, percent) + '%' }"></div>
    </div>
    <p v-if="total && value != null" class="mt-1.5 text-right text-xs text-gray-600 dark:text-gray-300">
      {{ size(value) }} / {{ size(total) }}
    </p>
  </div>
</template>
