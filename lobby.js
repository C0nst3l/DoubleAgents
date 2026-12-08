import { getErrorMessage, getSupabase } from './supabase-client.js';

const storedLobby = sessionStorage.getItem('double-agents-lobby');
const codeElement = document.querySelector('#lobbyCode');
const playerCountElement = document.querySelector('#playerCount');
const playerList = document.querySelector('#playerList');
const capacityFill = document.querySelector('#capacityFill');
const partyState = document.querySelector('#partyState');
const message = document.querySelector('#lobbyMessage');
const startHint = document.querySelector('#startHint');
const startButton = document.querySelector('#startButton');
const leaveButton = document.querySelector('#leaveButton');
const copyButton = document.querySelector('#copyCode');
const maxPlayers = 15;
const minimumPlayers = 7;
const heartbeatInterval = 20000;

let lobby;
let supabase;
let channel;
let heartbeatTimer;
let refreshing = false;

function showMessage(text, isError) {
  message.textContent = text;
  message.classList.toggle('error', Boolean(isError));
}

function redirectToWaiting(text) {
  sessionStorage.removeItem('double-agents-lobby');
  if (text) sessionStorage.setItem('double-agents-message', text);
  window.location.replace('index.html');
}

function redirectToGame() {
  window.location.replace(`game.html?code=${encodeURIComponent(lobby.code)}`);
}

function render(state) {
  const players = Array.isArray(state.players) ? state.players : [];
  codeElement.textContent = state.code || lobby.code;
  playerCountElement.textContent = String(players.length);
  capacityFill.style.width = `${Math.min(players.length / maxPlayers * 100, 100)}%`;
  playerList.replaceChildren();

  for (const player of players) {
    const row = document.createElement('li');
    row.className = `player-row${player.is_leader ? ' leader' : ''}`;

    const avatar = document.createElement('span');
    avatar.className = 'player-avatar';
    avatar.setAttribute('aria-hidden', 'true');
    avatar.textContent = player.display_name.trim().slice(0, 1).toUpperCase();

    const name = document.createElement('span');
    name.className = 'player-name';
    name.textContent = player.display_name;

    const role = document.createElement('span');
    role.className = 'player-badge';
    role.textContent = player.is_leader ? 'Party Leader' : '';

    const presence = document.createElement('span');
    presence.className = `player-presence${player.online ? ' online' : ''}`;
    presence.textContent = player.online ? 'Online' : 'Offline';

    row.append(avatar, name, role, presence);
    playerList.append(row);
  }

  partyState.innerHTML = '<span class="status-dot"></span> Waiting';
  const isLeader = state.leader_id === lobby.userId;
  const canStart = isLeader && state.active_count >= minimumPlayers && state.status === 'waiting';
  startButton.hidden = !isLeader;
  startButton.disabled = !canStart;

  if (!isLeader) {
    startHint.textContent = 'Only the Party Leader can start the mission.';
  } else if (state.active_count < minimumPlayers) {
    const remaining = minimumPlayers - state.active_count;
    startHint.textContent = `Need ${remaining} more online player${remaining === 1 ? '' : 's'} to start.`;
  } else {
    startHint.textContent = 'Your party is ready. Start when everyone is set.';
  }
}

async function refreshState() {
  if (refreshing) return;
  refreshing = true;
  try {
    const { data, error } = await supabase.rpc('get_lobby_state', {
      p_lobby_id: lobby.id
    });
    if (error) throw error;
    if (!data) throw new Error('The server returned an empty lobby response.');
    if (data.status === 'started') {
      redirectToGame();
      return;
    }
    if (data.status === 'closed') {
      redirectToWaiting('This lobby has closed.');
      return;
    }
    if (data.removed) {
      redirectToWaiting('Your place in this lobby expired. Join again with its code.');
      return;
    }
    render(data);
  } catch (error) {
    showMessage(getErrorMessage(error), true);
  } finally {
    refreshing = false;
  }
}

async function sendHeartbeat() {
  try {
    const { data, error } = await supabase.rpc('heartbeat_lobby', {
      p_lobby_id: lobby.id
    });
    if (error) throw error;
    if (data && data.status === 'started') redirectToGame();
    else if (data && data.status === 'closed') redirectToWaiting('This lobby has closed.');
    else if (data && data.status === 'removed') {
      redirectToWaiting('Your place in this lobby expired. Join again with its code.');
    }
  } catch (error) {
    showMessage(`Connection update failed: ${getErrorMessage(error)}`, true);
  }
}

async function startMission() {
  startButton.disabled = true;
  showMessage('Starting the mission…');
  try {
    const { data, error } = await supabase.rpc('start_lobby', {
      p_lobby_id: lobby.id
    });
    if (error) throw error;
    if (!data || data.status !== 'started') {
      throw new Error(data && data.error ? data.error : 'The server did not start the lobby.');
    }
    redirectToGame();
  } catch (error) {
    showMessage(getErrorMessage(error), true);
    await refreshState();
  }
}

async function leaveLobby() {
  leaveButton.disabled = true;
  try {
    const { error } = await supabase.rpc('leave_lobby', {
      p_lobby_id: lobby.id
    });
    if (error) throw error;
    redirectToWaiting();
  } catch (error) {
    leaveButton.disabled = false;
    showMessage(`Could not leave the lobby: ${getErrorMessage(error)}`, true);
  }
}

async function copyCode() {
  try {
    await navigator.clipboard.writeText(lobby.code);
    showMessage('Lobby code copied.');
  } catch (error) {
    showMessage(`Could not copy the lobby code: ${getErrorMessage(error)}`, true);
  }
}

async function init() {
  if (!storedLobby) {
    redirectToWaiting();
    return;
  }
  try {
    lobby = JSON.parse(storedLobby);
    if (!lobby.id || !lobby.code) throw new Error('Your saved lobby details are incomplete.');
    supabase = getSupabase();
    const { data: { session }, error } = await supabase.auth.getSession();
    if (error) throw error;
    if (!session) {
      redirectToWaiting('Your player session expired. Join the lobby again with its code.');
      return;
    }
    lobby.userId = session.user.id;

    const { data: state, error: stateError } = await supabase.rpc('get_lobby_state', {
      p_lobby_id: lobby.id
    });
    if (stateError) throw stateError;
    if (!state) throw new Error('The server returned an empty lobby response.');
    if (state.status === 'started') {
      redirectToGame();
      return;
    }
    if (state.status === 'closed') {
      redirectToWaiting('This lobby has closed.');
      return;
    }
    if (state.removed) {
      redirectToWaiting('Your place in this lobby expired. Join again with its code.');
      return;
    }

    render(state);
    channel = supabase
      .channel(`lobby:${lobby.id}`)
      .on('postgres_changes', {
        event: '*',
        schema: 'public',
        table: 'lobbies',
        filter: `id=eq.${lobby.id}`
      }, refreshState)
      .on('postgres_changes', {
        event: '*',
        schema: 'public',
        table: 'lobby_players',
        filter: `lobby_id=eq.${lobby.id}`
      }, refreshState)
      .subscribe((status) => {
        if (status === 'CHANNEL_ERROR' || status === 'TIMED_OUT') {
          showMessage('Live updates are reconnecting. Your lobby will keep trying.', true);
        }
      });

    heartbeatTimer = window.setInterval(sendHeartbeat, heartbeatInterval);
    document.addEventListener('visibilitychange', () => {
      if (document.visibilityState === 'visible') {
        sendHeartbeat();
        refreshState();
      }
    });
  } catch (error) {
    showMessage(getErrorMessage(error), true);
  }
}

startButton.addEventListener('click', startMission);
leaveButton.addEventListener('click', leaveLobby);
copyButton.addEventListener('click', copyCode);
window.addEventListener('pagehide', () => {
  if (heartbeatTimer) window.clearInterval(heartbeatTimer);
  if (channel) supabase.removeChannel(channel);
});

init();
