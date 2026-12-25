// SafeDeploy load test: does the service still meet its SLO under heavy traffic?
// Peak requests per second: PEAK=200 bash loadtest/run.sh   (default 50 = 10x normal)
// The thresholds ARE the pass/fail rule: k6 exits with an error if any is broken.
import http from "k6/http";
import { check } from "k6";

const PEAK = Number(__ENV.PEAK || 50);

export const options = {
  scenarios: {
    ramp: {
      executor: "ramping-arrival-rate", // fixed requests per second, like real users
      startRate: 5,
      timeUnit: "1s",
      preAllocatedVUs: Math.max(20, Math.min(200, Math.ceil(PEAK / 5))),
      maxVUs: Math.max(60, Math.min(400, PEAK)), // cap: protects the laptop's memory
      stages: [
        { target: PEAK, duration: "30s" }, // ramp up to the peak
        { target: PEAK, duration: "1m" },  // hold
        { target: 0, duration: "15s" },  // ramp down
      ],
    },
  },
  thresholds: {
    http_req_failed: ["rate<0.005"],   // same promise as the SLO: 99.5% succeed
    http_req_duration: ["p(95)<250"],  // 95% of requests answered within 250 ms
    dropped_iterations: ["count<10"],  // k6 really sent the traffic it planned
  },
};

export default function () {
  const res = http.get(__ENV.TARGET || "http://safedeploy.safedeploy.svc/");
  check(res, { "status is 200": (r) => r.status === 200 });
}
