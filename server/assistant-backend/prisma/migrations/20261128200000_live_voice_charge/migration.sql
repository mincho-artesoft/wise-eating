-- Voice is charged live while the microphone is on (heartbeat from the app).
ALTER TABLE "RealtimeSession" ADD COLUMN "usageMilli" BIGINT NOT NULL DEFAULT 0;
ALTER TABLE "RealtimeSession" ADD COLUMN "lastTickAt" TIMESTAMP(3);
