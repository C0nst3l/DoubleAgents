import { ensureAnonymousSession, getErrorMessage, getSupabase } from './supabase-client.js';
import { getStoryText } from './story.js';

const params = new URLSearchParams(window.location.search);
const code = (params.get('code') || '').trim();
const phaseLabel = document.querySelector('#phaseLabel');
const roundLabel = document.querySelector('#roundLabel');
const title = document.querySelector('#gameTitle');
const subtitle = document.querySelector('#gameSubtitle');
const content = document.querySelector('#gameContent');
const message = document.querySelector('#gameMessage');
const countdownLabel = document.querySelector('#countdownLabel');
const countdown = document.querySelector('#countdown');
const eliminatedBanner = document.querySelector('#eliminatedBanner');
const missionCode = document.querySelector('#missionCode');
const pollingInterval = 3000;

let supabase;
let channel;
let gameState;
let serverOffset = 0;
let renderedState = '';
let refreshing = false;
let advancing = false;
let animationFrame;
let pollTimer;
let countdownTimer;
let heartbeatTimer;

function showMessage(text, isError = false) {
  message.textContent = text;
  message.classList.toggle('error', Boolean(isError));
}

function redirectToWaiting(text) {
  if (text) sessionStorage.setItem('double-agents-message', text);
  window.location.replace('index.html');
}

function element(tagName, className, text) {
  const node = document.createElement(tagName);
  if (className) node.className = className;
  if (text !== undefined) node.textContent = text;
  return node;
}

function makeButton(label, action, className = 'button button-primary') {
  const button = element('button', className, label);
  button.type = 'button';
  button.addEventListener('click', () => action(button));
  return button;
}

function setHeader(label, heading, description = '') {
  phaseLabel.replaceChildren();
  const dot = element('span', 'status-dot');
  dot.setAttribute('aria-hidden', 'true');
  phaseLabel.append(dot, document.createTextNode(` ${label}`));
  title.textContent = heading;
  subtitle.textContent = description;
}

function setCountdownLabel(label) {
  countdownLabel.textContent = label;
}

function makeSectionHeading(text) {
  return element('h2', 'game-section-title', text);
}

function makePlayerList(players, options = {}) {
  const list = element('ul', 'game-player-list');
  for (const player of players) {
    const row = element('li', 'game-player-row');
    const name = element('span', 'game-player-name', player.display_name);
    row.append(name);

    if (options.showRole && player.role) {
      row.append(element('span', `role-tag ${player.role}`, player.role === 'double_agent' ? 'Double Agent' : 'Civilian'));
    }

    const status = options.statusText ? options.statusText(player) : null;
    if (status) row.append(element('span', 'game-player-status', status));
    list.append(row);
  }
  return list;
}

function makeVoteTally(result, heading = 'Vote tally') {
  const section = element('section', 'vote-tally');
  section.append(makeSectionHeading(heading));

  const counts = Array.isArray(result.counts) ? result.counts : [];
  if (counts.length) {
    const countList = element('ul', 'game-player-list');
    for (const item of counts) {
      const row = element('li', 'game-player-row');
      row.append(
        element('span', 'game-player-name', item.target_name),
        element('span', 'vote-count', `${item.votes} vote${item.votes === 1 ? '' : 's'}`)
      );
      countList.append(row);
    }
    section.append(countList);
  } else {
    section.append(element('p', 'field-hint', 'No votes were cast.'));
  }

  const votes = Array.isArray(result.votes) ? result.votes : [];
  if (votes.length) {
    const detailList = element('ul', 'ballot-list');
    for (const vote of votes) {
      const row = element('li', '', `${vote.voter_name} voted for ${vote.target_name}`);
      detailList.append(row);
    }
    section.append(detailList);
  }

  return section;
}

function showActionResult(button, rpcName, args, successText) {
  button.disabled = true;
  showMessage('Sending your action…');
  void (async () => {
    try {
      const { data, error } = await supabase.rpc(rpcName, args);
      if (error) throw error;
      if (data && data.status === 'phase_ended') {
        showMessage('That phase has ended. Updating the mission state.');
      } else {
        showMessage(successText);
      }
      await refreshState();
      button.disabled = false;
    } catch (error) {
      showMessage(getErrorMessage(error), true);
      button.disabled = false;
    }
  })();
}

function renderRoleReveal(state) {
  setHeader('ROLE REVEAL', 'Your orders are classified.', 'Keep your role secret. Double Agents can identify one another below.');
  setCountdownLabel('Briefing closes in');

  const roleHeading = state.caller.role === 'double_agent' ? 'Double Agent' : 'Civilian';
  const rolePanel = element('div', `role-reveal-card ${state.caller.role}`);
  rolePanel.append(
    element('span', 'card-tag', 'YOUR ROLE'),
    element('strong', 'role-reveal-name', roleHeading),
    element('p', 'role-reveal-copy', state.caller.role === 'double_agent'
      ? 'Work with your fellow agents in secret. Each night, choose a living Civilian.'
      : 'Survive, listen closely, and identify the Double Agents.')
  );
  content.replaceChildren(rolePanel);

  if (state.caller.role === 'double_agent') {
    const allies = state.agent_names.filter((player) => player.user_id !== state.caller.user_id);
    const allyPanel = element('section', 'game-section');
    allyPanel.append(makeSectionHeading('Your fellow Double Agents'));
    allyPanel.append(allies.length
      ? makePlayerList(allies, { statusText: (player) => player.is_alive ? 'Alive' : 'Eliminated' })
      : element('p', 'field-hint', 'You are the only Double Agent.'));
    content.append(allyPanel);
  }

  const readyPanel = element('div', 'phase-progress');
  const readyCount = element('p', 'field-hint', `${state.role_ready} / ${state.player_count} soldiers briefed`);
  readyCount.setAttribute('role', 'status');
  readyCount.setAttribute('aria-live', 'polite');
  readyPanel.append(readyCount);
  if (!state.caller.role_ready) {
    readyPanel.append(makeButton('Yes, I understand', (button) => {
      showActionResult(button, 'ack_role', { p_game_id: state.game_id }, 'Acknowledged.');
    }));
  } else {
    readyPanel.append(element('p', 'ready-status', 'Orders acknowledged. Waiting for the rest of the team.'));
  }
  content.append(readyPanel);
}

function renderStory(state) {
  const isIntro = state.phase === 'story_intro';
  const passage = getStoryText(state.story_key);
  setHeader(
    isIntro ? 'MISSION BRIEFING' : `ADVANCE // DAY ${state.round}`,
    isIntro ? 'Behind enemy lines.' : 'The alliance advances.',
    isIntro ? 'Listen to the briefing before the first night.' : 'The unit presses deeper into enemy territory.'
  );
  setCountdownLabel('Next page in');

  const story = element('p', 'story-copy');
  story.setAttribute('aria-live', 'off');
  const announcement = element('p', 'visually-hidden', passage);
  announcement.setAttribute('aria-live', 'polite');
  announcement.setAttribute('aria-atomic', 'true');
  content.replaceChildren(story, announcement);

  if (window.matchMedia('(prefers-reduced-motion: reduce)').matches) {
    story.textContent = passage;
    return;
  }

  if (animationFrame) window.cancelAnimationFrame(animationFrame);
  const start = Date.parse(state.phase_started_at);
  const end = Date.parse(state.phase_deadline);
  const typewriterDuration = Math.max(1000, end - start - 2500);

  const draw = () => {
    const elapsed = Math.max(0, Date.now() + serverOffset - start);
    const progress = Math.min(1, elapsed / typewriterDuration);
    story.textContent = passage.slice(0, Math.floor(passage.length * progress));
    if (progress < 1) animationFrame = window.requestAnimationFrame(draw);
  };
  draw();
}

function renderNight(state) {
  setHeader('NIGHT', 'The camp sleeps…', 'The night watch keeps silent. Dawn will come for everyone.');
  setCountdownLabel('Dawn in');
  content.classList.add('night-content');
  const camp = element('div', 'night-scene');
  camp.append(element('span', 'moon-mark', '☾'));
  camp.append(element('p', 'night-message', 'The camp sleeps. The stars keep watch.'));
  content.replaceChildren(camp);

  const canAct = state.caller.is_alive && state.caller.role === 'double_agent';
  const canSpectate = !state.caller.is_alive;
  if (!canAct && !canSpectate) {
    const living = state.players.filter((player) => player.is_alive);
    const roster = element('section', 'game-section');
    roster.append(makeSectionHeading('The surviving soldiers'));
    roster.append(makePlayerList(living));
    content.append(roster);
    return;
  }

  const agents = element('section', 'game-section');
  agents.append(makeSectionHeading('Double Agent watch'));
  agents.append(makePlayerList(state.agent_names, {
    statusText: (player) => player.is_alive ? 'Alive' : 'Eliminated'
  }));
  content.append(agents);

  const currentPicks = element('section', 'game-section');
  currentPicks.append(makeSectionHeading('Current target selections'));
  const picks = state.night_picks || [];
  if (picks.length) {
    const list = element('ul', 'ballot-list');
    for (const pick of picks) {
      list.append(element('li', '', `${pick.voter_name} has selected ${pick.target_name}`));
    }
    currentPicks.append(list);
  } else {
    currentPicks.append(element('p', 'field-hint', 'No targets have been selected yet.'));
  }
  content.append(currentPicks);

  if (!canAct) return;

  const targets = state.night_targets || [];
  const targetPanel = element('section', 'game-section');
  targetPanel.append(makeSectionHeading('Choose a target'));
  targetPanel.append(element('p', 'field-hint', 'Your selection can be changed until the night ends.'));
  const targetList = element('div', 'target-grid');
  for (const target of targets) {
    const selected = target.user_id === state.own_night_target;
    const button = makeButton(
      selected ? `${target.display_name} — selected` : target.display_name,
      (actionButton) => showActionResult(
        actionButton,
        'submit_night_vote',
        { p_game_id: state.game_id, p_round_no: state.round, p_target_id: target.user_id },
        'Target selection recorded.'
      ),
      `button ${selected ? 'button-primary' : 'button-secondary'} target-button`
    );
    button.setAttribute('aria-pressed', String(selected));
    targetList.append(button);
  }
  targetPanel.append(targetList);
  content.append(targetPanel);
}

function renderDawn(state) {
  setHeader('DAWN', 'A soldier is missing.', 'The camp wakes to the cost of the night.');
  setCountdownLabel('Next phase in');
  const result = state.result || {};
  const announcement = element('div', 'result-announcement');
  announcement.setAttribute('role', 'status');
  announcement.append(element('p', 'eyebrow', 'NIGHT REPORT'));
  announcement.append(element('h2', 'result-name', result.victim_name || 'No soldier was lost.'));
  if (result.victim_name) {
    announcement.append(element('p', 'hero-copy', 'did not survive the night.'));
  } else {
    announcement.append(element('p', 'hero-copy', 'The camp made it through the night.'));
  }
  content.replaceChildren(announcement);

  if (result.random_tie && Array.isArray(result.tie_candidates) && result.tie_candidates.length > 1) {
    const animation = element('p', 'tie-animation');
    animation.setAttribute('aria-live', 'off');
    content.append(animation);
    const duration = Math.max(1200, Math.min(5000, Date.parse(state.phase_deadline) - (Date.now() + serverOffset)));
    const started = Date.now();
    let index = 0;
    const tick = () => {
      const elapsed = Date.now() - started;
      const progress = Math.min(1, elapsed / duration);
      const interval = 90 + Math.floor(progress * 500);
      animation.textContent = result.tie_candidates[index % result.tie_candidates.length].display_name;
      index += 1;
      if (elapsed < duration) window.setTimeout(tick, interval);
      else animation.textContent = result.victim_name || '';
    };
    tick();
  }

  if (result.winner) {
    content.append(element('p', 'winner-callout', result.winner === 'civilians'
      ? 'All Double Agents have been eliminated.'
      : 'The Double Agents have the advantage.'));
  }
}

function renderDiscussion(state) {
  setHeader('DISCUSSION', 'Who can the alliance trust?', 'Talk it out with your team. The site will keep time.');
  setCountdownLabel('Discussion ends in');

  const living = state.players.filter((player) => player.is_alive);
  const roster = element('section', 'game-section');
  roster.append(makeSectionHeading('Living soldiers'));
  roster.append(makePlayerList(living));
  content.replaceChildren(roster);

  const controls = element('div', 'phase-progress');
  const readyCount = element('p', 'field-hint', `${state.discussion_ready} / ${state.alive_count} want to end early`);
  readyCount.setAttribute('role', 'status');
  readyCount.setAttribute('aria-live', 'polite');
  controls.append(readyCount);
  if (state.caller.is_alive && !state.caller.discussion_ready) {
    controls.append(makeButton('End discussion early', (button) => {
      showActionResult(button, 'end_discussion_early', { p_game_id: state.game_id }, 'Your request is recorded.');
    }, 'button button-secondary'));
  } else if (state.caller.is_alive) {
    controls.append(element('p', 'ready-status', 'You are ready to move on.'));
  }
  content.append(controls);
}

function renderVote(state) {
  const isRunoff = state.phase === 'runoff';
  content.replaceChildren();
  setHeader(
    isRunoff ? 'RUNOFF VOTE' : 'ALLIANCE VOTE',
    isRunoff ? 'The vote is tied.' : 'Choose who to remove.',
    isRunoff
      ? 'Only the tied soldiers can be eliminated. Cast a new vote.'
      : 'Votes stay private until the ballot closes.'
  );
  setCountdownLabel('Voting ends in');

  if (isRunoff && state.result && state.result.kind === 'day_tie') {
    content.append(makeVoteTally(state.result, 'First-round tally'));
    const candidates = Array.isArray(state.runoff_candidates) ? state.runoff_candidates : [];
    const tied = element('section', 'game-section');
    tied.append(makeSectionHeading('Tied soldiers'));
    tied.append(makePlayerList(candidates));
    content.append(tied);
  }

  const allowed = isRunoff
    ? new Set((state.runoff_candidates || []).map((player) => player.user_id))
    : null;
  const targets = state.players.filter((player) =>
    player.is_alive &&
    player.user_id !== state.caller.user_id &&
    (!allowed || allowed.has(player.user_id))
  );

  const ballot = element('section', 'game-section');
  ballot.append(makeSectionHeading('Cast your ballot'));
  if (!state.caller.is_alive) {
    ballot.append(element('p', 'field-hint', 'Eliminated soldiers cannot vote.'));
  } else if (!targets.length) {
    ballot.append(element('p', 'field-hint', 'There are no eligible targets.'));
  } else {
    const targetList = element('div', 'target-grid');
    for (const target of targets) {
      const selected = target.user_id === state.own_day_target;
      const button = makeButton(
        selected ? `${target.display_name} — your vote` : target.display_name,
        (actionButton) => showActionResult(
          actionButton,
          'submit_day_vote',
          {
            p_game_id: state.game_id,
            p_round_no: state.round,
            p_vote_stage: state.vote_stage,
            p_target_id: target.user_id
          },
          'Your vote is recorded and remains private until the ballot closes.'
        ),
        `button ${selected ? 'button-primary' : 'button-secondary'} target-button`
      );
      button.setAttribute('aria-pressed', String(selected));
      targetList.append(button);
    }
    ballot.append(targetList);
    ballot.append(element('p', 'field-hint', state.own_day_target
      ? 'Your vote is recorded. You may change it before voting ends.'
      : 'Choose one living player. You cannot vote for yourself.'));
  }
  content.append(ballot);
}

function renderVoteResult(state) {
  setHeader('VOTE RESULT', 'The alliance has decided.', 'The completed ballot is now public.');
  setCountdownLabel('Next phase in');
  const result = state.result || {};
  const eliminated = element('div', 'result-announcement');
  eliminated.setAttribute('role', 'status');
  eliminated.append(element('p', 'eyebrow', 'ELIMINATED'));

  if (result.eliminated_name) {
    eliminated.append(element('h2', 'result-name', result.eliminated_name));
    const roleName = result.eliminated_role === 'double_agent' ? 'Double Agent' : 'Civilian';
    eliminated.append(element('p', 'role-reveal-outcome', `was a ${roleName}.`));
  } else {
    eliminated.append(element('h2', 'result-name', 'No one was eliminated.'));
  }
  content.replaceChildren(eliminated);
  if (result.first_round) {
    content.append(makeVoteTally(result.first_round, 'First-round tally'));
  }
  content.append(makeVoteTally(result, result.vote_stage === 2 ? 'Runoff tally' : 'Vote tally'));

  if (result.random_tie && Array.isArray(result.tie_candidates) && result.tie_candidates.length > 1) {
    const names = result.tie_candidates.map((id) =>
      (state.players.find((player) => player.user_id === id) || {}).display_name
    ).filter(Boolean);
    if (names.length > 1) {
      const animation = element('p', 'tie-animation');
      animation.setAttribute('aria-live', 'off');
      content.append(animation);
      const duration = Math.max(1200, Math.min(5000, Date.parse(state.phase_deadline) - (Date.now() + serverOffset)));
      const started = Date.now();
      let index = 0;
      const tick = () => {
        const elapsed = Date.now() - started;
        const progress = Math.min(1, elapsed / duration);
        animation.textContent = names[index % names.length];
        index += 1;
        if (elapsed < duration) window.setTimeout(tick, 90 + Math.floor(progress * 500));
        else animation.textContent = result.eliminated_name || '';
      };
      tick();
    }
  }

  if (result.winner) {
    content.append(element('p', 'winner-callout', result.winner === 'civilians'
      ? 'The Civilians have won.'
      : 'The Double Agents have won.'));
  }
}

function renderGameOver(state) {
  setHeader('MISSION COMPLETE', 'The mission is over.', 'Every identity is now revealed.');
  countdownLabel.textContent = '';
  countdown.textContent = '';

  const winner = state.winner === 'civilians' ? 'The Civilians win.' : 'The Double Agents win.';
  content.replaceChildren(element('p', 'winner-callout game-winner', winner));
  content.append(makeSectionHeading('Final roles'));
  content.append(makePlayerList(state.players, { showRole: true }));
  content.append(makeButton('Return to waiting room', () => window.location.assign('index.html'), 'button button-secondary'));
}

function renderState(state) {
  if (animationFrame) {
    window.cancelAnimationFrame(animationFrame);
    animationFrame = null;
  }
  content.classList.remove('night-content');
  eliminatedBanner.hidden = state.caller.is_alive;
  roundLabel.textContent = state.phase === 'game_over' ? '' : `ROUND ${state.round}`;
  missionCode.textContent = state.lobby_code;
  showMessage('');

  switch (state.phase) {
    case 'role_reveal':
      renderRoleReveal(state);
      break;
    case 'story_intro':
    case 'story_advance':
      renderStory(state);
      break;
    case 'night':
      renderNight(state);
      break;
    case 'dawn':
      renderDawn(state);
      break;
    case 'discussion':
      renderDiscussion(state);
      break;
    case 'vote':
    case 'runoff':
      renderVote(state);
      break;
    case 'vote_result':
      renderVoteResult(state);
      break;
    case 'game_over':
      renderGameOver(state);
      break;
    default:
      setHeader('MISSION', 'Synchronizing the mission…');
      content.replaceChildren();
  }

  if (!state.caller.is_alive && state.phase !== 'game_over') {
    const roster = element('section', 'game-section spectator-roles');
    roster.append(makeSectionHeading('Spectator intelligence — all roles revealed'));
    roster.append(makePlayerList(state.players, {
      showRole: true,
      statusText: (player) => player.is_alive ? 'Alive' : 'Eliminated'
    }));
    content.append(roster);
  }
}

function updateCountdown() {
  if (!gameState || !gameState.phase_deadline || gameState.phase === 'game_over') {
    countdown.textContent = '';
    return;
  }
  const remainingMs = Math.max(0, Date.parse(gameState.phase_deadline) - (Date.now() + serverOffset));
  const seconds = Math.ceil(remainingMs / 1000);
  const minutes = Math.floor(seconds / 60);
  const remainder = seconds % 60;
  countdown.textContent = `${String(minutes).padStart(2, '0')}:${String(remainder).padStart(2, '0')}`;
  if (remainingMs <= 0) void advanceAndRefresh();
}

async function advanceAndRefresh() {
  if (advancing || !gameState) return;
  advancing = true;
  try {
    const { error } = await supabase.rpc('advance_phase', { p_game_id: gameState.game_id });
    if (error) throw error;
    await refreshState();
  } catch (error) {
    showMessage(getErrorMessage(error), true);
  } finally {
    advancing = false;
  }
}

function fingerprint(state) {
  const { server_now, ...stableState } = state;
  return JSON.stringify(stableState);
}

async function refreshState() {
  if (refreshing) return;
  refreshing = true;
  try {
    if (gameState) {
      const { error: advanceError } = await supabase.rpc('advance_phase', {
        p_game_id: gameState.game_id
      });
      if (advanceError) throw advanceError;
    }

    const { data, error } = await supabase.rpc('get_game_state', { p_code: code });
    if (error) throw error;
    if (!data || !data.game_id || !data.caller) {
      throw new Error('The server returned an invalid game response.');
    }
    gameState = data;
    serverOffset = Date.parse(data.server_now) - Date.now();

    const nextFingerprint = fingerprint(data);
    if (nextFingerprint !== renderedState) {
      renderState(data);
      renderedState = nextFingerprint;
    }
    updateCountdown();
  } catch (error) {
    const detail = getErrorMessage(error);
    if (
      detail.includes('not a player in this game') ||
      detail.includes('not started a game') ||
      detail.includes('This lobby code is invalid')
    ) {
      redirectToWaiting(`${detail} Join a current lobby to play.`);
      return;
    }
    showMessage(detail, true);
  } finally {
    refreshing = false;
  }
}

async function init() {
  if (!/^\d{6}$/.test(code)) {
    redirectToWaiting('Open the mission with its six-digit lobby code.');
    return;
  }

  try {
    supabase = getSupabase();
    await ensureAnonymousSession(supabase);
    missionCode.textContent = code;
    await refreshState();
    if (!gameState) return;

    const { error: advanceError } = await supabase.rpc('advance_phase', {
      p_game_id: gameState.game_id
    });
    if (advanceError) throw advanceError;
    await refreshState();

    await supabase.realtime.setAuth();
    channel = supabase
      .channel(`game:${gameState.game_id}`, { config: { private: true } })
      .on('broadcast', { event: 'refresh' }, () => refreshState())
      .subscribe((status) => {
        if (status === 'CHANNEL_ERROR' || status === 'TIMED_OUT') {
          showMessage('Live updates are reconnecting. The mission will keep checking for changes.', true);
        }
      });

    pollTimer = window.setInterval(refreshState, pollingInterval);
    countdownTimer = window.setInterval(updateCountdown, 250);
    heartbeatTimer = window.setInterval(async () => {
      if (!gameState) return;
      try {
        const { error } = await supabase.rpc('heartbeat_game', { p_game_id: gameState.game_id });
        if (error) throw error;
      } catch (error) {
        showMessage(`Connection update failed: ${getErrorMessage(error)}`, true);
      }
    }, 20000);
  } catch (error) {
    showMessage(getErrorMessage(error), true);
  }
}

document.addEventListener('visibilitychange', () => {
  if (document.visibilityState === 'visible') void refreshState();
});

window.addEventListener('pagehide', () => {
  if (pollTimer) window.clearInterval(pollTimer);
  if (countdownTimer) window.clearInterval(countdownTimer);
  if (heartbeatTimer) window.clearInterval(heartbeatTimer);
  if (animationFrame) window.cancelAnimationFrame(animationFrame);
  if (channel) supabase.removeChannel(channel);
});

init();
