import { defineConfig, devices } from '@playwright/test'

const url = process.env['PHOTOS_TEST_URL'] ?? 'http://localhost:8097'

export default defineConfig({
  testDir: 'tests/e2e',
  outputDir: 'test-results',
  fullyParallel: true,
  workers: 3,
  timeout: 120_000,
  expect: { timeout: 30_000 },
  forbidOnly: true,
  reporter: 'list',
  use: { baseURL: url, locale: 'de-DE', timezoneId: 'Europe/Berlin', trace: 'off' },
  projects: [
    { name: 'chromium', use: devices['Desktop Chrome'] },
    { name: 'firefox', use: devices['Desktop Firefox'] },
    { name: 'webkit', use: devices['Desktop Safari'] },
  ],
})
