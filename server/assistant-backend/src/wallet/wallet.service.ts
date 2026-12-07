import { Injectable } from '@nestjs/common';
import { LedgerDirection, LedgerSource, Prisma } from '@prisma/client';
import { MILLI, PRODUCTS } from '../config';
import { PrismaService } from '../prisma.service';

type Tx = Prisma.TransactionClient;

const INSTALLMENT_PRODUCT_IDS = Object.entries(PRODUCTS)
  .filter(([, p]) => (p.installments ?? 1) > 1)
  .map(([id]) => id);

/** Adds `months` calendar months in UTC, clamping day-of-month to the target month's end. */
export function addMonthsUTC(anchor: Date, months: number): Date {
  const year = anchor.getUTCFullYear();
  const month = anchor.getUTCMonth() + months;
  const day = anchor.getUTCDate();
  const lastDayOfTarget = new Date(Date.UTC(year, month + 1, 0)).getUTCDate();
  return new Date(
    Date.UTC(
      year,
      month,
      Math.min(day, lastDayOfTarget),
      anchor.getUTCHours(),
      anchor.getUTCMinutes(),
      anchor.getUTCSeconds(),
      anchor.getUTCMilliseconds(),
    ),
  );
}

export function dueInstallmentIndices(anchor: Date, expires: Date | null, installments: number, now: Date): number[] {
  const due: number[] = [];
  for (let i = 0; i < installments; i++) {
    const unlockAt = addMonthsUTC(anchor, i);
    if (unlockAt > now) break;
    if (expires && unlockAt >= expires) break;
    due.push(i);
  }
  return due;
}

export interface BalanceView {
  /** Whole credits, rounded down, for display. */
  credits: number;
  balanceMilli: string;
}

/** The credit ledger: append-only rows; the balance is their sum. */
@Injectable()
export class WalletService {
  constructor(private readonly prisma: PrismaService) {}

  /**
   * Grants any due monthly installments for active yearly subscriptions of a device.
   * Idempotent: each month `k` uses key `appstore:${transactionId}:m${k}`.
   */
  async grantDueInstallments(deviceId: string, now: Date = new Date()): Promise<number> {
    if (INSTALLMENT_PRODUCT_IDS.length === 0) return 0;
    const subs = await this.prisma.appStoreTransaction.findMany({
      where: {
        deviceId,
        kind: 'subscription',
        revocationDate: null,
        productId: { in: INSTALLMENT_PRODUCT_IDS },
      },
    });
    if (subs.length === 0) return 0;

    let grantedTotal = 0;
    for (const sub of subs) {
      const product = PRODUCTS[sub.productId];
      const installments = product?.installments ?? 1;
      if (!product || installments <= 1) continue;

      const anchor = sub.purchaseDate ?? sub.createdAt;
      const due = dueInstallmentIndices(anchor, sub.expiresDate, installments, now);
      if (due.length === 0) continue;

      const keys = due.map((i) => `appstore:${sub.transactionId}:m${i}`);
      const existing = await this.prisma.creditLedgerEntry.findMany({
        where: { idempotencyKey: { in: keys } },
        select: { idempotencyKey: true },
      });
      const existingSet = new Set(existing.map((e) => e.idempotencyKey));
      const missing = due.filter((i) => !existingSet.has(`appstore:${sub.transactionId}:m${i}`));
      if (missing.length === 0) continue;

      await this.serializable(async (db) => {
        // Re-check revocation inside serializable transaction.
        const fresh = await db.appStoreTransaction.findUnique({ where: { transactionId: sub.transactionId } });
        if (!fresh || fresh.revocationDate) return;
        for (const i of missing) {
          const added = await this.credit(
            deviceId,
            BigInt(product.credits) * MILLI,
            LedgerSource.SUBSCRIPTION_GRANT,
            `appstore:${sub.transactionId}:m${i}`,
            { productId: sub.productId, credits: product.credits, installment: i + 1, installments },
            db,
          );
          if (added) grantedTotal += product.credits;
        }
      });
    }
    return grantedTotal;
  }

  async balanceMilli(deviceId: string, tx: Tx = this.prisma): Promise<bigint> {
    if (tx === this.prisma) {
      await this.grantDueInstallments(deviceId);
    }
    const rows = await tx.creditLedgerEntry.groupBy({
      by: ['direction'],
      where: { deviceId },
      _sum: { amountMilli: true },
    });
    let total = 0n;
    for (const r of rows) {
      const sum = r._sum.amountMilli ?? 0n;
      total += r.direction === LedgerDirection.CREDIT ? sum : -sum;
    }
    return total;
  }

  async view(deviceId: string): Promise<BalanceView> {
    const milli = await this.balanceMilli(deviceId);
    return { credits: Number(milli / MILLI), balanceMilli: milli.toString() };
  }

  /** Adds credits once per idempotency key; returns false when already applied. */
  async credit(
    deviceId: string,
    amountMilli: bigint,
    source: LedgerSource,
    idempotencyKey: string,
    metadata?: Prisma.InputJsonValue,
    tx?: Tx,
  ): Promise<boolean> {
    const run = async (t: Tx) => {
      const existing = await t.creditLedgerEntry.findUnique({ where: { idempotencyKey } });
      if (existing) return false;
      await t.creditLedgerEntry.create({
        data: { deviceId, direction: LedgerDirection.CREDIT, source, amountMilli, idempotencyKey, metadata },
      });
      return true;
    };
    return tx ? run(tx) : this.serializable(run);
  }

  /**
   * Charges up to the balance (never below zero) once per idempotency key.
   * Returns what was charged and whether the balance is now empty.
   */
  async debit(
    deviceId: string,
    amountMilli: bigint,
    idempotencyKey: string,
    metadata?: Prisma.InputJsonValue,
    tx?: Tx,
  ): Promise<{ chargedMilli: bigint; balanceMilli: bigint; insufficient: boolean; duplicate: boolean }> {
    const run = async (t: Tx) => {
      const existing = await t.creditLedgerEntry.findUnique({ where: { idempotencyKey } });
      const before = await this.balanceMilli(deviceId, t);
      if (existing) {
        return { chargedMilli: existing.amountMilli, balanceMilli: before, insufficient: before <= 0n, duplicate: true };
      }
      const charge = amountMilli <= 0n ? 0n : amountMilli > before ? (before > 0n ? before : 0n) : amountMilli;
      if (charge > 0n) {
        await t.creditLedgerEntry.create({
          data: {
            deviceId,
            direction: LedgerDirection.DEBIT,
            source: LedgerSource.USAGE,
            amountMilli: charge,
            idempotencyKey,
            metadata,
          },
        });
      }
      const after = before - charge;
      return { chargedMilli: charge, balanceMilli: after, insufficient: amountMilli > before || after <= 0n, duplicate: false };
    };
    return tx ? run(tx) : this.serializable(run);
  }

  /** Serializable transaction with retry on write conflicts (P2034). */
  async serializable<T>(fn: (tx: Tx) => Promise<T>): Promise<T> {
    for (let attempt = 0; ; attempt++) {
      try {
        return await this.prisma.$transaction(fn, { isolationLevel: Prisma.TransactionIsolationLevel.Serializable });
      } catch (error) {
        const code = (error as { code?: string }).code;
        if ((code === 'P2034' || code === 'P2002') && attempt < 4) continue;
        throw error;
      }
    }
  }
}
