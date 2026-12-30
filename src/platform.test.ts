import { AbodeLightsPlatform } from './platform';
import * as lightApi from './utils/light.api';

jest.mock('uuid', () => ({ v4: () => 'mock-uuid' }));
// color-convert is ESM only, which Jest can't require on older Node versions.
jest.mock('color-convert', () => ({ __esModule: true, default: {} }));
jest.mock('./utils/light.api');
// homebridge 2.6+ is ESM only. platform.ts only needs it for CharacteristicEventTypes.
jest.mock('homebridge', () => ({ CharacteristicEventTypes: { GET: 'get', SET: 'set' } }));

describe('AbodeLightsPlatform error handling', () => {
  let platform: AbodeLightsPlatform;
  const log = { debug: jest.fn(), info: jest.fn(), warn: jest.fn(), error: jest.fn() };

  beforeEach(() => {
    jest.clearAllMocks();
    const api = { hap: { Service: {}, Characteristic: {} }, on: jest.fn() };
    platform = new AbodeLightsPlatform(log as any, {} as any, api as any);
  });

  it('logs instead of rejecting when polling fails', async () => {
    jest.mocked(lightApi.getDevices).mockRejectedValue(new Error('Abode is down'));

    await expect(platform.refreshDevices()).resolves.toBeUndefined();
    expect(log.error).toHaveBeenCalledWith('Failed to refreshDevices', 'Abode is down');
  });

  it('logs instead of rejecting when looking up a new device fails', async () => {
    jest.mocked(lightApi.getDevice).mockRejectedValue(new Error('Abode is down'));

    await expect(platform.handleDeviceUpdated('new-device')).resolves.toBeUndefined();
    expect(log.error).toHaveBeenCalledWith('Failed to handleDeviceUpdated', 'Abode is down');
  });
});
