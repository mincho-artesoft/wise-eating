import { HttpException, HttpStatus, Injectable, Logger, NotFoundException, OnModuleDestroy, OnModuleInit } from '@nestjs/common';
import { Device, RealtimeSessionStatus, UsageKind } from '@prisma/client';
import { createHash } from 'crypto';
import { AssistantPurpose, realtimeInstructions, realtimeTools } from '../assistant/assistant-config';
import { chargeMilliForCost, config, MILLI } from '../config';
import { OpenAIClient } from '../openai/openai.client';
import { PrismaService } from '../prisma.service';
import { WalletService } from '../wallet/wallet.service';
import { breakdown, costMicros, OpenAIUsage } from './pricing';

export class InsufficientCreditsException extends HttpException {
  constructor(balanceMilli: bigint) {
    super(
      { statusCode: 402, error: 'insufficient_credits', message: 'Not enough credits.', balanceMilli: balanceMilli.toString() },
      HttpStatus.PAYMENT_REQUIRED,
    );
  }
}

export function safetyIdentifier(deviceId: string) {
  return createHash('sha256').update(`ayura-assistant:${deviceId}`).digest('hex');
}

interface ClientSecretResponse {
  value?: string;
  expires_at?: number;
  client_secret?: { value?: string; expires_at?: number };
  session?: { id?: string };
}

@Injectable()
export class RealtimeService implements OnModuleInit, OnModuleDestroy {
  private readonly logger = new Logger(RealtimeService.name);
  private sweeper?: NodeJS.Timeout;

  constructor(
    private readonly prisma: PrismaService,
    private readonly wallet: WalletService,
    private readonly openai: OpenAIClient,
  ) {}

  onModuleInit() {
    if (process.env.NODE_ENV !== 'test') {
      this.sweeper = setInterval(() => void this.sweepExpired().catch(() => undefined), 60_000);
    }
  }

  onModuleDestroy() {
    if (this.sweeper) clearInterval(this.sweeper);
  }

  /** The session config sent to OpenAI; instructions and tools come only from the server. */
  sessionConfig(purpose: AssistantPurpose) {
    return {
      type: 'realtime',
      model: config.realtimeModel,
      instructions: realtimeInstructions(purpose),
      output_modalities: ['audio'],
      max_output_tokens: 1024,
      tool_choice: 'auto',
      tools: realtimeTools(purpose),
      audio: {
        input: {
          format: { type: 'audio/pcm', rate: 24000 },
          noise_reduction: { type: 'near_field' },
          transcription: { model: config.transcriptionModel },
          turn_detection: { type: 'semantic_vad', eagerness: 'medium', create_response: true, interrupt_response: true },
        },
        output: { format: { type: 'audio/pcm', rate: 24000 }, voice: config.realtimeVoice },
      },
    };
  }

  async createClientSecret(device: Device, purpose: AssistantPurpose) {
    // One voice session per device: end the previous one first.
    const open = await this.prisma.realtimeSession.findMany({ where: { deviceId: device.id, status: RealtimeSessionStatus.ACTIVE } });
    for (const s of open) await this.end(device, s.id);

    const balance = await this.wallet.balanceMilli(device.id);
    if (balance < BigInt(Math.ceil(config.minCreditsToStart * 1000))) throw new InsufficientCreditsException(balance);

    const session = await this.prisma.realtimeSession.create({
      data: { deviceId: device.id, purpose, model: config.realtimeModel },
    });
    const response = await this.openai.post<ClientSecretResponse>('/realtime/client_secrets', {
      expires_after: { anchor: 'created_at', seconds: config.clientSecretSeconds },
      session: this.sessionConfig(purpose),
    });
    const value = response.value ?? response.client_secret?.value;
    const expiresAt = response.expires_at ?? response.client_secret?.expires_at;
    if (!value) {
      await this.prisma.realtimeSession.update({ where: { id: session.id }, data: { status: RealtimeSessionStatus.ENDED, endedAt: new Date() } });
      throw new HttpException('No client secret from OpenAI.', HttpStatus.BAD_GATEWAY);
    }
    await this.prisma.realtimeSession.update({
      where: { id: session.id },
      data: { secretExpiresAt: expiresAt ? new Date(expiresAt * 1000) : null },
    });
    return {
      sessionId: session.id,
      clientSecret: value,
      expiresAt,
      model: config.realtimeModel,
      maxMinutes: config.voiceSessionMaxMinutes,
      safetyIdentifier: safetyIdentifier(device.id),
      wallet: await this.wallet.view(device.id),
    };
  }

  /**
   * The floor for the time the microphone has been on, prorated to the second:
   * it is what makes the balance go down live, even in a silent conversation.
   */
  private floorMilli(startedAt: Date, at: Date) {
    const ms = Math.min(Math.max(0, at.getTime() - startedAt.getTime()), config.voiceSessionMaxMinutes * 60_000);
    return BigInt(Math.ceil((ms / 60_000) * config.voiceFloorCreditsPerMinute * 1000));
  }

  private expired(session: { status: RealtimeSessionStatus; startedAt: Date }) {
    const ageMinutes = (Date.now() - session.startedAt.getTime()) / 60_000;
    return session.status !== RealtimeSessionStatus.ACTIVE || ageMinutes > config.voiceSessionMaxMinutes;
  }

  /** Records one usage report from the app (idempotent per event id). */
  async recordUsage(
    device: Device,
    sessionId: string,
    event: { eventId: string; kind: 'response' | 'transcription'; usage: OpenAIUsage },
  ) {
    const session = await this.prisma.realtimeSession.findFirst({ where: { id: sessionId, deviceId: device.id } });
    if (!session) throw new NotFoundException('Unknown voice session.');
    if (this.expired(session)) {
      return { insufficientCredits: true, ended: true, wallet: await this.wallet.view(device.id) };
    }
    const model = event.kind === 'transcription' ? config.transcriptionModel : session.model;
    const cost = costMicros(model, event.usage);
    const charge = chargeMilliForCost(cost);
    const key = `rt:${session.id}:${event.kind}:${event.eventId}`;
    const t = breakdown(event.usage);
    const now = new Date();

    const result = await this.wallet.serializable(async (tx) => {
      const existing = await tx.usageEvent.findUnique({ where: { idempotencyKey: key } });
      if (existing) return { duplicate: true, insufficient: false };
      const fresh = await tx.realtimeSession.findUniqueOrThrow({ where: { id: session.id } });
      const usageMilli = fresh.usageMilli + charge;
      const floor = this.floorMilli(fresh.startedAt, now);
      // The session costs the larger of its usage and its floor; debit what is still owed.
      const target = usageMilli > floor ? usageMilli : floor;
      const owed = target > fresh.chargedMilli ? target - fresh.chargedMilli : 0n;
      const debit = await this.wallet.debit(device.id, owed, key, { sessionId, kind: event.kind }, tx);
      await tx.usageEvent.create({
        data: {
          deviceId: device.id,
          kind: event.kind === 'transcription' ? UsageKind.REALTIME_TRANSCRIPTION : UsageKind.REALTIME_RESPONSE,
          model,
          purpose: session.purpose,
          sessionId,
          inputTextTokens: t.textIn,
          inputAudioTokens: t.audioIn,
          inputImageTokens: t.imageIn,
          cachedInputTokens: t.cachedText + t.cachedAudio,
          outputTextTokens: t.textOut,
          outputAudioTokens: t.audioOut,
          costMicrosUSD: cost,
          chargedMilli: debit.chargedMilli,
          idempotencyKey: key,
        },
      });
      await tx.realtimeSession.update({
        where: { id: session.id },
        data: { usageMilli, chargedMilli: { increment: debit.chargedMilli }, lastTickAt: now },
      });
      return { duplicate: false, insufficient: debit.insufficient };
    });
    return { insufficientCredits: result.insufficient, ended: false, wallet: await this.wallet.view(device.id) };
  }

  /**
   * Heartbeat while the microphone is on: debits the floor for the time so far,
   * so the balance in the app goes down while the person is talking (or silent).
   */
  async tick(device: Device, sessionId: string) {
    const session = await this.prisma.realtimeSession.findFirst({ where: { id: sessionId, deviceId: device.id } });
    if (!session) throw new NotFoundException('Unknown voice session.');
    if (this.expired(session)) {
      return { insufficientCredits: true, ended: true, wallet: await this.wallet.view(device.id) };
    }
    const now = new Date();
    const insufficient = await this.wallet.serializable(async (tx) => {
      const fresh = await tx.realtimeSession.findUniqueOrThrow({ where: { id: session.id } });
      const debited = await this.chargeUpTo(tx, device, fresh, now);
      await tx.realtimeSession.update({
        where: { id: session.id },
        data: { chargedMilli: { increment: debited.chargedMilli }, lastTickAt: now },
      });
      return debited.insufficient;
    });
    return { insufficientCredits: insufficient, ended: false, wallet: await this.wallet.view(device.id) };
  }

  /** Debits the floor up to `at` where usage has not already covered it. */
  private async chargeUpTo(
    tx: Parameters<Parameters<WalletService['serializable']>[0]>[0],
    device: Device,
    session: { id: string; purpose: string; model: string; startedAt: Date; usageMilli: bigint; chargedMilli: bigint },
    at: Date,
  ) {
    const floor = this.floorMilli(session.startedAt, at);
    const target = session.usageMilli > floor ? session.usageMilli : floor;
    if (target <= session.chargedMilli) {
      const balance = await this.wallet.balanceMilli(device.id, tx);
      return { chargedMilli: 0n, insufficient: balance <= 0n };
    }
    const key = `rt:${session.id}:floor:${target}`;
    const debit = await this.wallet.debit(device.id, target - session.chargedMilli, key, { sessionId: session.id }, tx);
    if (debit.chargedMilli > 0n && !debit.duplicate) {
      await tx.usageEvent.create({
        data: {
          deviceId: device.id,
          kind: UsageKind.REALTIME_MINUTE_FLOOR,
          model: session.model,
          purpose: session.purpose,
          sessionId: session.id,
          costMicrosUSD: 0n,
          chargedMilli: debit.chargedMilli,
          idempotencyKey: key,
        },
      });
    }
    return { chargedMilli: debit.duplicate ? 0n : debit.chargedMilli, insufficient: debit.insufficient };
  }

  /**
   * Ends a session and charges the floor up to its end. A session the app
   * left without ending (killed, lost network) ends at its last heartbeat.
   */
  async end(device: Device, sessionId: string, at?: Date) {
    const session = await this.prisma.realtimeSession.findFirst({ where: { id: sessionId, deviceId: device.id } });
    if (!session) throw new NotFoundException('Unknown voice session.');
    if (session.status !== RealtimeSessionStatus.ACTIVE) return { wallet: await this.wallet.view(device.id) };
    const endedAt = at ?? new Date();
    await this.wallet.serializable(async (tx) => {
      const fresh = await tx.realtimeSession.findUnique({ where: { id: session.id } });
      if (!fresh || fresh.status !== RealtimeSessionStatus.ACTIVE) return;
      const debited = await this.chargeUpTo(tx, device, fresh, endedAt);
      await tx.realtimeSession.update({
        where: { id: session.id },
        data: { status: RealtimeSessionStatus.ENDED, endedAt, chargedMilli: { increment: debited.chargedMilli } },
      });
    });
    const seconds = Math.max(0, Math.round((endedAt.getTime() - session.startedAt.getTime()) / 1000));
    return { minutes: Math.round(seconds / 6) / 10, seconds, wallet: await this.wallet.view(device.id) };
  }

  /** Ends sessions past their maximum length or without a heartbeat for 90 seconds. */
  async sweepExpired() {
    const now = Date.now();
    const cutoff = new Date(now - config.voiceSessionMaxMinutes * 60_000);
    const silent = new Date(now - 90_000);
    const stale = await this.prisma.realtimeSession.findMany({
      where: {
        status: RealtimeSessionStatus.ACTIVE,
        OR: [{ startedAt: { lt: cutoff } }, { lastTickAt: { lt: silent } }, { lastTickAt: null, startedAt: { lt: silent } }],
      },
      include: { device: true },
      take: 100,
    });
    for (const s of stale) {
      const max = new Date(s.startedAt.getTime() + config.voiceSessionMaxMinutes * 60_000);
      const last = s.lastTickAt ?? s.startedAt;
      const at = last < max ? last : max;
      await this.end(s.device, s.id, at).catch((e) => this.logger.warn(`sweep ${s.id}: ${e}`));
    }
    return stale.length;
  }
}

export const milliToCredits = (milli: bigint) => Number(milli / MILLI);
