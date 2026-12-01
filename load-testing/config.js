export const BASE_URL = __ENV.BASE_URL || 'http://152.66.245.139:22290';

// Load profile parameters
export const TARGET_VUS = Number(__ENV.VUS || 1);
export const HOLD_DURATION = __ENV.HOLD_DURATION || '10s';
export const RAMP_UP_DURATION = __ENV.RAMP_UP_DURATION || '15s';
export const RAMP_DOWN_DURATION = __ENV.RAMP_DOWN_DURATION || '15s';
export const MAX_HTTP_FAILURE_RATE = Number(__ENV.MAX_HTTP_FAILURE_RATE ?? 0);
export const MIN_CHECK_PASS_RATE = Number(__ENV.MIN_CHECK_PASS_RATE ?? 1);

// Closed workload: each VU starts the next request as soon as the previous
// request completes. This measures concurrency, not a fixed requests-per-second
// load.
export const LOAD_OPTIONS = {
  thresholds: {
    http_req_failed: [`rate<=${MAX_HTTP_FAILURE_RATE}`],
    checks: [`rate>=${MIN_CHECK_PASS_RATE}`],
  },
  scenarios: {
    load_profile: {
      executor: 'ramping-vus',
      startVUs: 0,
      stages: [
        {
          duration: RAMP_UP_DURATION,
          target: TARGET_VUS,
        },
        {
          duration: HOLD_DURATION,
          target: TARGET_VUS,
        },
        {
          duration: RAMP_DOWN_DURATION,
          target: 0,
        },
      ],
      gracefulRampDown: '30s',
    },
  },
};
