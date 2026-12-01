import http from 'k6/http';
import { check } from 'k6';
import { BASE_URL, LOAD_OPTIONS } from '../config.js';

export const options = LOAD_OPTIONS;

export default function () {
  const response = http.get(`${BASE_URL}/chain/db`, {
    tags: { scenario: 'chain-db' },
  });

  check(response, {
    'status is 200': (r) => r.status === 200,
  });
}
