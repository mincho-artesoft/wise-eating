import {
  BadRequestException,
  ConflictException,
  ForbiddenException,
  Injectable,
  Logger,
} from '@nestjs/common';
import { JwtService } from '@nestjs/jwt';
import { Device, LedgerSource } from '@prisma/client';
import { config, MILLI } from '../config';
import { PrismaService } from '../prisma.service';
import { WalletService } from '../wallet/wallet.service';
import { DeviceCheckClient } from './device-check';

export type GrantState = 'available' | 'used' | 'disabled';

@Injectable()
export class DevicesService {
  private readonly logger = new Logger(DevicesService.name);

  constructor(
    private readonly prisma: PrismaService,
    private readonly jwt: JwtService,
    private readonly wallet: WalletService,
    private readonly deviceCheck: DeviceCheckClient,
  ) {}

  async register(input: { installId: string }) {
    if (!/^[A-Za-z0-9-]{16,64}$/.test(input.installId)) throw new BadRequestException('installId is invalid');

    const device = await this.prisma.device.upsert({
      where: { installId: input.installId },
      create: { installId: input.installId },
      update: { lastSeenAt: new Date() },
    });
    if (device.blocked) throw new ForbiddenException('This device is blocked.');

    const token = await this.jwt.signAsync({ sub: device.id }, { expiresIn: '30d' });
    return {
      token,
      deviceId: device.id,
      appAccountToken: device.appAccountToken,
      wallet: await this.wallet.view(device.id),
      onboardingGrant: await this.grantState(device),
    };
  }

  async grantState(device: Device): Promise<GrantState> {
    if (!config.onboardingGrantEnabled) return 'disabled';
    const used = await this.prisma.onboardingGrant.findFirst({
      where: {
        OR: [
          { deviceId: device.id },
          { installId: device.installId },
        ],
      },
    });
    return used ? 'used' : 'available';
  }

  /**
   * The onboarding grant, once per device: our own records first, then Apple's
   * DeviceCheck bit 0, which survives reinstalling and erasing the app.
   */
  async claimOnboardingGrant(device: Device, input: { deviceCheckToken?: string }) {
    if (!config.onboardingGrantEnabled) throw new ForbiddenException('The welcome credits are not offered.');
    if ((await this.grantState(device)) === 'used') throw new ConflictException('The welcome credits were already given.');

    let bits: { bit0: boolean; bit1: boolean } | undefined;
    if (this.deviceCheck.isConfigured && input.deviceCheckToken) {
      bits = await this.deviceCheck.query(input.deviceCheckToken);
      if (bits.bit0) throw new ConflictException('The welcome credits were already given on this device.');
    } else if (config.deviceCheckRequired) {
      throw new ForbiddenException('DeviceCheck is required.');
    }

    const credits = config.onboardingGrantCredits;
    try {
      await this.wallet.serializable(async (tx) => {
        await tx.onboardingGrant.create({
          data: {
            deviceId: device.id,
            installId: device.installId,
            deviceCheckBits: bits ? `${Number(bits.bit0)}${Number(bits.bit1)}` : null,
            credits,
          },
        });
        await this.wallet.credit(device.id, BigInt(credits) * MILLI, LedgerSource.ONBOARDING_GRANT, `onboarding:${device.id}`, { credits }, tx);
      });
    } catch (error) {
      if ((error as { code?: string }).code === 'P2002') throw new ConflictException('The welcome credits were already given.');
      throw error;
    }

    if (bits && input.deviceCheckToken) {
      try {
        await this.deviceCheck.update(input.deviceCheckToken, { bit0: true, bit1: bits.bit1 });
      } catch {
        // Our own rows still block this install; Apple's bit is retried on the next claim.
        this.logger.warn(`DeviceCheck bit not set for device ${device.id}`);
      }
    }
    return { granted: credits, wallet: await this.wallet.view(device.id) };
  }
}
