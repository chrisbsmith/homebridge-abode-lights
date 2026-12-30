import { AbodeEventType, ORIGIN, USER_AGENT, getAuthCookie, renewSession } from './api';

import { EventEmitter } from 'events';
import WebSocket from 'ws';
import { log } from './api';

export const AbodeEvents = new EventEmitter();
export const DEVICE_UPDATED = 'device_updated';
export const SOCKET_CONNECTED = 'socket_connected';
export const SOCKET_DISCONNECTED = 'socket_disconnected';

// Devices that sent an update within the last DEBOUNCE_MS. Tracked per device so that
// an update from one device doesn't suppress updates from the others.
const DEBOUNCE_MS = 500;
const recentlyUpdated = new Set<string>();
const processEvent = (event: unknown) => {
  // log.debug('Processing a WS Event: ', event);
  if (!Array.isArray(event)) return;
  if (event[0] !== AbodeEventType.DeviceUpdate) return;

  const deviceId = event[1];
  if (!deviceId || recentlyUpdated.has(deviceId)) return;

  recentlyUpdated.add(deviceId);
  setTimeout(() => recentlyUpdated.delete(deviceId), DEBOUNCE_MS);

  AbodeEvents.emit(DEVICE_UPDATED, deviceId);
};

const WS_URL = 'wss://my.goabode.com/socket.io/?EIO=3&transport=websocket';

let SOCKET_OPEN = false;

export const openSocket = (): void => {
  if (SOCKET_OPEN) return;

  const ws = new WebSocket(WS_URL, {
    headers: {
      Cookie: getAuthCookie(),
      Origin: ORIGIN,
      'User-Agent': USER_AGENT,
    },
  });

  let ping: NodeJS.Timeout | undefined;

  ws.on('open', () => {
    SOCKET_OPEN = true;
    // ws.send() throws while the socket is still connecting, so only ping once it's open.
    ping = setInterval(() => ws.send(2), 25000);
    AbodeEvents.emit(SOCKET_CONNECTED);
  });

  ws.on('close', () => {
    SOCKET_OPEN = false;
    clearInterval(ping);
    AbodeEvents.emit(SOCKET_DISCONNECTED);
    reopenSocket();
  });

  ws.on('message', (data) => {
    try {
      const messageString = data.toString();

      if (messageString.includes(`"Not Authorized"`)) {
        ws.close();
        return;
      }

      if (!messageString.startsWith('0{')) {
        reopenWait = reopenWaitStart;
      }

      const messageJson = messageString.replace(/^[:\d]*/, '');
      if (!messageJson) return;
      const message = JSON.parse(messageJson);

      processEvent(message);
    } catch (error: any) {
      log.debug('Failed to parse message', error.message);
    }
  });

  ws.on('error', (error) => {
    log.debug('WebSocket error', error.message);
  });
};

const reopenWaitStart = 1000;
let reopenWait = reopenWaitStart;
const reopenSocket = () => {
  setTimeout(async () => {
    try {
      await renewSession();
      openSocket();
    } catch (error: any) {
      log.debug('Failed to reopenSocket', error.message);
    }
  }, reopenWait);
  reopenWait = reopenWait * 2;
};
