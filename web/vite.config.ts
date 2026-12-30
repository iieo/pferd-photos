import { resolve } from 'node:path'
import { defineConfig } from 'vitest/config'

const file = (name: string) => resolve(import.meta.dirname, name)

export default defineConfig({
  base: '/s/',
  build: {
    // Televisions keep their browser for years.
    target: ['chrome105', 'safari16.4', 'firefox115'],
    // The content security policy allows fonts and scripts only as files of their own.
    assetsInlineLimit: 0,
    modulePreload: { polyfill: false },
    rolldownOptions: {
      input: { index: file('index.html'), tv: file('tv.html'), sw: file('src/sw.ts') },
      output: {
        entryFileNames: (chunk) =>
          chunk.name === 'sw' ? 'sw.js' : 'assets/[name]-[hash].js',
      },
    },
  },
  worker: { format: 'es' },
  server: { proxy: { '/v1': 'http://localhost:8080' } },
  test: { include: ['tests/unit/**/*.test.ts'] },
})
