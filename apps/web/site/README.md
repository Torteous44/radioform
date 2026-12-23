# Radioform Marketing Site

Next.js marketing and documentation site for Radioform.

## Stack

- Next.js 16
- React 19
- Tailwind CSS 4
- TypeScript

## Development

```bash
npm install
npm run dev
```

Visit http://localhost:3000

## Deployment

Deploy to Vercel, or run on any Node.js >= 20.9 host with `next start`. The build is isolated from macOS-specific components.

```bash
npm ci
npm run build
npm run start
```

No Cloudflare Pages adapter is configured; use a Node.js host (such as Vercel) for the Next.js server build.
