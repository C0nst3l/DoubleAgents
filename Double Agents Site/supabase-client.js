import { createClient } from 'https://esm.sh/@supabase/supabase-js@2';
import { SUPABASE_ANON_KEY, SUPABASE_URL } from './supabase-config.js';

let client;

export function getSupabase() {
  if (client) return client;

  if (
    SUPABASE_URL.includes('YOUR-PROJECT') ||
    SUPABASE_ANON_KEY === 'YOUR_SUPABASE_ANON_KEY'
  ) {
    throw new Error('Add your Supabase project URL and anon key to supabase-config.js.');
  }

  client = createClient(SUPABASE_URL, SUPABASE_ANON_KEY);
  return client;
}

export async function ensureAnonymousSession(supabase) {
  const { data: { session }, error: sessionError } = await supabase.auth.getSession();
  if (sessionError) throw sessionError;
  if (session) return session;

  const { data, error } = await supabase.auth.signInAnonymously();
  if (error) throw error;
  if (!data.session) throw new Error('Anonymous sign-in did not return a session.');
  return data.session;
}

export function getErrorMessage(error) {
  const message = error && typeof error.message === 'string'
    ? error.message
    : 'An unexpected error occurred.';

  if (message.includes('Invalid login credentials') || message.includes('Anonymous sign-ins are disabled')) {
    return 'Anonymous sign-in is unavailable. Enable it in Supabase Authentication settings and try again.';
  }

  return message;
}
