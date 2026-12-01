import { defineConfig, devices } from '@playwright/test';

/**
 * Configuración de las pruebas E2E (slice-25).
 *
 * Apunta a la web del compose: Nginx sirve el build de Flutter Web en el 8081
 * y proxya `/api` y `/hubs` hacia la API. No se levanta nada desde acá: el
 * entorno tiene que estar arriba (`docker compose up -d --build`) y el global
 * setup verifica que responda antes de correr un test.
 *
 * Los dos proyectos separan los dos perfiles del producto: el panel de
 * administración en escritorio y el flujo del cliente en un viewport mobile.
 */
const baseURL = process.env.E2E_BASE_URL ?? 'http://localhost:8081';
const enCI = Boolean(process.env.CI);

export default defineConfig({
  testDir: './tests',
  // La web es una sola instancia compartida: paralelizar dentro de un archivo
  // es seguro, entre archivos se serializa para no pelearse por el mismo
  // lavadero semilla.
  fullyParallel: false,
  forbidOnly: enCI,
  retries: enCI ? 2 : 0,
  workers: enCI ? 1 : undefined,
  timeout: 60_000,
  expect: {
    // Flutter Web recompone el árbol de semántica tras cada frame: dar margen.
    timeout: 15_000,
  },
  reporter: [
    ['list'],
    ['html', { open: 'never', outputFolder: 'playwright-report' }],
  ],
  outputDir: 'test-results',
  use: {
    baseURL,
    trace: 'on-first-retry',
    screenshot: 'only-on-failure',
    video: 'retain-on-failure',
    locale: 'es-AR',
    timezoneId: 'America/Argentina/Buenos_Aires',
  },
  projects: [
    {
      name: 'desktop-admin',
      testMatch: /admin-.*\.spec\.ts/,
      use: {
        ...devices['Desktop Chrome'],
        viewport: { width: 1440, height: 900 },
      },
    },
    {
      name: 'mobile-cliente',
      testMatch: /cliente-.*\.spec\.ts/,
      use: {
        ...devices['Pixel 7'],
      },
    },
  ],
});
