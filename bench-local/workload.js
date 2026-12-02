import { options as upstream } from './upstream.js';
export { latest, older, previous, detail, setup } from './upstream.js';
export const options = upstream;
if (__ENV.SMOKE_DURATION) {
  for (const scenario of Object.values(options.scenarios)) {
    scenario.stages[0].duration = __ENV.SMOKE_DURATION;
  }
}
