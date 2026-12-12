import { defineConfig } from 'vite';
import react from '@vitejs/plugin-react';

export default defineConfig({
  base: './',
  // Keep the README download stable across releases.
  build: {
    rollupOptions: {
      output: {
        assetFileNames: asset => asset.names.includes('foveo-extension.zip')
          ? '[name][extname]'
          : 'assets/[name]-[hash][extname]',
      },
    },
  },
  plugins: [react()],
});
