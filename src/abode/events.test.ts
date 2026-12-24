import { EventEmitter } from 'events';

const mockSockets: FakeSocket[] = [];
const mockRenewSession = jest.fn();

class FakeSocket extends EventEmitter {
  isOpen = false;
  send = jest.fn(() => {
    // Matches ws, which throws when sending before the connection is established.
    if (!this.isOpen) {
      throw new Error('WebSocket is not open: readyState 0 (CONNECTING)');
    }
  });

  close = jest.fn();

  constructor() {
    super();
    mockSockets.push(this);
  }

  open() {
    this.isOpen = true;
    this.emit('open');
  }

  deviceUpdate(id: string) {
    this.emit('message', `42["com.goabode.device.update","${id}"]`);
  }
}

jest.mock('ws', () => ({ __esModule: true, default: FakeSocket }));
jest.mock('./api', () => ({
  getAuthCookie: () => 'cookie',
  renewSession: mockRenewSession,
  log: { debug: jest.fn() },
}));

describe('Abode websocket events', () => {
  let events: typeof import('./events');
  let updated: string[];

  beforeEach(() => {
    jest.useFakeTimers();
    jest.resetModules();
    mockSockets.length = 0;
    mockRenewSession.mockReset().mockResolvedValue(undefined);

    events = require('./events');
    updated = [];
    events.AbodeEvents.on(events.DEVICE_UPDATED, (id: string) => updated.push(id));
    events.openSocket();
  });

  afterEach(() => {
    jest.clearAllTimers();
    jest.useRealTimers();
  });

  it('delivers updates from different devices that arrive together', () => {
    mockSockets[0].deviceUpdate('lamp1');
    mockSockets[0].deviceUpdate('lamp2');

    expect(updated).toEqual(['lamp1', 'lamp2']);
  });

  it('debounces repeated updates from the same device', () => {
    mockSockets[0].deviceUpdate('lamp1');
    mockSockets[0].deviceUpdate('lamp1');
    expect(updated).toEqual(['lamp1']);

    jest.advanceTimersByTime(500);
    mockSockets[0].deviceUpdate('lamp1');
    expect(updated).toEqual(['lamp1', 'lamp1']);
  });

  it('does not ping until the socket is open', () => {
    expect(() => jest.advanceTimersByTime(60000)).not.toThrow();
    expect(mockSockets[0].send).not.toHaveBeenCalled();

    mockSockets[0].open();
    jest.advanceTimersByTime(25000);
    expect(mockSockets[0].send).toHaveBeenCalledTimes(1);
  });

  it('stops pinging, renews the session and reconnects after a close', async () => {
    mockSockets[0].open();
    mockSockets[0].emit('close');
    await jest.advanceTimersByTimeAsync(1000);

    expect(mockRenewSession).toHaveBeenCalledTimes(1);
    expect(mockSockets).toHaveLength(2);

    await jest.advanceTimersByTimeAsync(25000);
    expect(mockSockets[0].send).not.toHaveBeenCalled();
  });
});
