// Chat-Room in the browser: one WebSocket to the server, messages drawn with textContent only
// (never innerHTML), so nothing anyone types can run as code on someone else's page.
(() => {
  'use strict';

  const socketUrl = window.CHAT_CONFIG && window.CHAT_CONFIG.socketUrl;
  const $ = (id) => document.getElementById(id);
  const list = $('messages');
  const empty = $('empty');
  const status = $('status');
  const notice = $('notice');
  const form = $('composer');
  const nameInput = $('name');
  const textInput = $('text');
  const sendButton = $('send');
  const soundButton = $('sound');
  const ding = $('ding');

  const PING_EVERY_MS = 8 * 60 * 1000; // API Gateway closes a connection after 10 idle minutes
  const seen = new Set();
  let socket = null;
  let retryDelay = 1000;
  let pingTimer = null;

  // Remember the name and the sound setting on this device.
  nameInput.value = localStorage.getItem('chat-room:name') || '';
  let soundOn = localStorage.getItem('chat-room:sound') !== 'off';
  const showSound = () => {
    soundButton.textContent = soundOn ? 'Sound on' : 'Sound off';
    soundButton.setAttribute('aria-pressed', String(soundOn));
  };
  showSound();
  soundButton.addEventListener('click', () => {
    soundOn = !soundOn;
    localStorage.setItem('chat-room:sound', soundOn ? 'on' : 'off');
    showSound();
  });

  const timeFormat = new Intl.DateTimeFormat(undefined, { hour: 'numeric', minute: '2-digit' });
  const dayFormat = new Intl.DateTimeFormat(undefined, { day: 'numeric', month: 'short' });
  function when(iso) {
    const date = new Date(iso);
    if (Number.isNaN(date.getTime())) return '';
    const today = new Date().toDateString() === date.toDateString();
    return today ? timeFormat.format(date) : `${dayFormat.format(date)}, ${timeFormat.format(date)}`;
  }

  function el(tag, className, text) {
    const node = document.createElement(tag);
    if (className) node.className = className;
    if (text !== undefined) node.textContent = text;
    return node;
  }

  function addMessage(message) {
    if (!message || seen.has(message.id)) return false;
    seen.add(message.id);
    const mine = message.name === nameInput.value.trim();
    const item = el('li', mine ? 'message mine' : 'message');
    const avatar = el('img', 'avatar');
    avatar.src = 'avatar.png';
    avatar.alt = '';
    const body = el('div', 'body');
    const meta = el('p', 'meta');
    meta.append(el('span', 'author', message.name), el('time', 'time', when(message.sentAt)));
    meta.lastChild.dateTime = message.sentAt;
    body.append(meta, el('p', 'text', message.text));
    item.append(avatar, body);

    const nearBottom = list.scrollHeight - list.scrollTop - list.clientHeight < 80;
    list.append(item);
    while (list.children.length > 200) list.firstElementChild.remove();
    if (nearBottom || mine) list.scrollTop = list.scrollHeight;
    empty.hidden = true;
    return true;
  }

  function setStatus(text, state) {
    status.textContent = text;
    status.dataset.state = state;
    sendButton.disabled = state !== 'online';
  }

  function connect() {
    if (!socketUrl) {
      setStatus('Not set up yet: this page has no server address.', 'offline');
      return;
    }
    setStatus('Connecting…', 'connecting');
    socket = new WebSocket(socketUrl);

    socket.addEventListener('open', () => {
      retryDelay = 1000;
      setStatus('Live', 'online');
      socket.send(JSON.stringify({ action: 'history' }));
      clearInterval(pingTimer);
      pingTimer = setInterval(() => {
        if (socket.readyState === WebSocket.OPEN) socket.send(JSON.stringify({ action: 'ping' }));
      }, PING_EVERY_MS);
    });

    socket.addEventListener('message', (event) => {
      let data;
      try { data = JSON.parse(event.data); } catch { return; }
      if (data.type === 'history') {
        data.messages.forEach(addMessage);
        empty.hidden = list.children.length > 0;
        list.scrollTop = list.scrollHeight;
      } else if (data.type === 'message') {
        const added = addMessage(data.message);
        const fromSomeoneElse = data.message.name !== nameInput.value.trim();
        if (added && fromSomeoneElse && soundOn) ding.play().catch(() => {});
      } else if (data.type === 'error') {
        notice.textContent = data.error;
      }
    });

    socket.addEventListener('close', () => {
      clearInterval(pingTimer);
      setStatus('Reconnecting…', 'connecting');
      setTimeout(connect, retryDelay);
      retryDelay = Math.min(retryDelay * 2, 30000);
    });
  }

  function send() {
    const name = nameInput.value.trim();
    const text = textInput.value.trim();
    notice.textContent = '';
    if (!name) { nameInput.focus(); notice.textContent = 'Enter your name first.'; return; }
    if (!text) { textInput.focus(); return; }
    if (!socket || socket.readyState !== WebSocket.OPEN) { notice.textContent = 'Not connected yet. Try again in a moment.'; return; }
    localStorage.setItem('chat-room:name', name);
    socket.send(JSON.stringify({ action: 'send', name, text }));
    textInput.value = '';
    textInput.style.height = '';
    textInput.focus();
  }

  form.addEventListener('submit', (event) => { event.preventDefault(); send(); });
  textInput.addEventListener('keydown', (event) => {
    if (event.key === 'Enter' && !event.shiftKey && !event.isComposing) { event.preventDefault(); send(); }
  });
  // Let the message box grow with what's typed, up to a few lines.
  textInput.addEventListener('input', () => {
    textInput.style.height = 'auto';
    textInput.style.height = `${Math.min(textInput.scrollHeight, 160)}px`;
  });

  connect();
})();
