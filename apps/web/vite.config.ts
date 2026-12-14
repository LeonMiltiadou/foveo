import { fileURLToPath } from 'node:url';
import { defineConfig } from 'vite';
import react from '@vitejs/plugin-react';

export default defineConfig({
  base: './',
  // Keep the README download stable across releases.
  build: {
    rollupOptions: {
      input: {
        main: fileURLToPath(new URL('./index.html', import.meta.url)),
        privacy: fileURLToPath(new URL('./privacy.html', import.meta.url)),
      },
      output: {
        assetFileNames: asset => asset.names.includes('foveo-extension.zip')
          ? '[name][extname]'
          : 'assets/[name]-[hash][extname]',
      },
    },
  },
  plugins: [react()],
});
