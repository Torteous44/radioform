import type { Metadata } from "next";
import Link from "next/link";

export const metadata: Metadata = {
  title: "Page not found",
  robots: {
    index: false,
    follow: false,
  },
};

export default function NotFound() {
  return (
    <main className="min-h-screen flex items-center justify-center px-4">
      <div className="text-center font-mono text-sm space-y-2">
        <p className="text-neutral-600">404</p>
        <p>Page not found</p>
        <p>
          <Link
            href="/"
            className="underline hover:text-neutral-700 focus-visible:outline-2 focus-visible:outline-offset-2"
          >
            Back to home
          </Link>
        </p>
      </div>
    </main>
  );
}
