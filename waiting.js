import { ensureAnonymousSession, getErrorMessage, getSupabase } from './supabase-client.js';

const createName = document.querySelector('#createName');
const joinName = document.querySelector('#joinName');
const codeInput = document.querySelector('#lobbyCode');
const createButton = document.querySelector('#createButton');
const joinButton = document.querySelector('#joinButton');
const message = document.querySelector('#pageMessage');
const setupNotice = document.querySelector('#setupNotice');

function showMessage(text, isError) {
  message.textContent = text;
  message.classList.toggle('error', Boolean(isError));
}

function setBusy(isBusy) {
  createButton.disabled = isBusy;
  joinButton.disabled = isBusy;
}

function saveLobbyAndContinue(lobby, name) {
  sessionStorage.setItem('double-agents-lobby', JSON.stringify({
    id: lobby.lobby_id,
    code: lobby.lobby_code,
    name
  }));
  window.location.assign('lobby.html');
}

async function prepareSession() {
  const supabase = getSupabase();
  await ensureAnonymousSession(supabase);
  return supabase;
}

async function createLobby() {
  const name = createName.value.trim();
  if (!name) {
    showMessage('Enter a display name to create a lobby.', true);
    createName.focus();
    return;
  }

  setBusy(true);
  showMessage('Creating your lobby…');
  try {
    const supabase = await prepareSession();
    const isDemo = name === 'ADMINBUGTEST2608';
    const { data, error } = await supabase.rpc(
      isDemo ? 'create_demo_lobby' : 'create_lobby',
      isDemo ? {} : { p_display_name: name }
    );
    if (error) throw error;
    if (!data || !data.lobby_id || !data.lobby_code) {
      throw new Error('The server returned an invalid lobby response.');
    }
    saveLobbyAndContinue(data, name);
  } catch (error) {
    const detail = getErrorMessage(error);
    if (detail.includes('supabase-config.js')) setupNotice.hidden = false;
    showMessage(detail, true);
  } finally {
    setBusy(false);
  }
}

async function joinLobby() {
  const name = joinName.value.trim();
  const code = codeInput.value.trim();

  if (!name) {
    showMessage('Enter a display name to join a lobby.', true);
    joinName.focus();
    return;
  }
  if (!/^\d{6}$/.test(code)) {
    showMessage('Enter a valid six-digit lobby code.', true);
    codeInput.focus();
    return;
  }

  setBusy(true);
  showMessage('Looking up your lobby…');
  try {
    const supabase = await prepareSession();
    const { data, error } = await supabase.rpc('join_lobby', {
      p_code: code,
      p_display_name: name
    });
    if (error) throw error;
    if (data && data.error) throw new Error(data.error);
    if (!data || !data.lobby_id || !data.lobby_code) {
      throw new Error('The server returned an invalid lobby response.');
    }
    saveLobbyAndContinue(data, name);
  } catch (error) {
    const detail = getErrorMessage(error);
    if (detail.includes('supabase-config.js')) setupNotice.hidden = false;
    showMessage(detail, true);
  } finally {
    setBusy(false);
  }
}

createButton.addEventListener('click', createLobby);
joinButton.addEventListener('click', joinLobby);
codeInput.addEventListener('input', () => {
  codeInput.value = codeInput.value.replace(/\D/g, '').slice(0, 6);
});

for (const input of [createName, joinName]) {
  input.addEventListener('keydown', (event) => {
    if (event.key === 'Enter') {
      event.preventDefault();
      input === createName ? createLobby() : joinLobby();
    }
  });
}

try {
  getSupabase();
} catch (error) {
  setupNotice.hidden = false;
  showMessage(getErrorMessage(error), true);
}

const priorMessage = sessionStorage.getItem('double-agents-message');
if (priorMessage) {
  sessionStorage.removeItem('double-agents-message');
  showMessage(priorMessage, false);
}
