import { NestExpressApplication } from '@nestjs/platform-express';
import { randomUUID } from 'crypto';
import request from 'supertest';
import { authed, BUNDLE_ID, FakeNetwork, makeApp, register, resetDatabase } from './helpers';

function unsignedJWS(payload: object) {
  const part = (o: object) => Buffer.from(JSON.stringify(o)).toString('base64url');
  return `${part({ alg: 'ES256' })}.${part(payload)}.sig`;
}

describe('App Store credits', () => {
  let app: NestExpressApplication;
  const net = new FakeNetwork();
  let restore: () => void;

  beforeAll(async () => {
    restore = net.install();
    ({ app } = await makeApp());
  });
  afterAll(async () => {
    await app.close();
    restore();
  });
  beforeEach(async () => {
    await resetDatabase(app);
  });

  it('grants a pack once per transaction and takes it back on refund', async () => {
    const { token, body } = await register(app);
    const api = authed(app, token);
    const transactionId = randomUUID();
    const tx = {
      transactionId,
      originalTransactionId: transactionId,
      productId: 'ayurveda.asana.yoga.credits.small',
      bundleId: BUNDLE_ID,
      appAccountToken: body.appAccountToken,
      environment: 'Sandbox',
      purchaseDate: Date.now(),
    };
    const first = await api.post('/api/app-store/transactions').send({ signedTransactionInfo: unsignedJWS(tx) }).expect(200);
    expect(first.body.granted).toBe(300);
    const again = await api.post('/api/app-store/transactions').send({ signedTransactionInfo: unsignedJWS(tx) }).expect(200);
    expect(again.body.granted).toBe(0);
    expect(again.body.wallet.credits).toBe(300);

    await request(app.getHttpServer())
      .post('/api/app-store/notifications')
      .send({ signedPayload: unsignedJWS({ notificationType: 'REFUND', data: { environment: 'Sandbox', signedTransactionInfo: unsignedJWS({ ...tx, revocationDate: Date.now() }) } }) })
      .expect(200);
    const wallet = await api.get('/api/wallet').expect(200);
    expect(wallet.body.wallet.credits).toBe(0);
  });

  it('grants each subscription period and refuses another app', async () => {
    const { token, body } = await register(app);
    const api = authed(app, token);
    const original = randomUUID();
    for (const id of [original, randomUUID()]) {
      const tx = { transactionId: id, originalTransactionId: original, productId: 'ayurveda.asana.yoga.premium', bundleId: BUNDLE_ID, appAccountToken: body.appAccountToken, environment: 'Sandbox' };
      await request(app.getHttpServer())
        .post('/api/app-store/notifications')
        .send({ signedPayload: unsignedJWS({ notificationType: 'DID_RENEW', data: { environment: 'Sandbox', signedTransactionInfo: unsignedJWS(tx) } }) })
        .expect(200);
    }
    expect((await api.get('/api/wallet')).body.wallet.credits).toBe(1000);

    const foreign = { transactionId: randomUUID(), productId: 'ayurveda.asana.yoga.credits.large', bundleId: 'com.other.app', environment: 'Sandbox' };
    await api.post('/api/app-store/transactions').send({ signedTransactionInfo: unsignedJWS(foreign) }).expect(403);

    // No Ads and Advanced plans also grant their configured period credits.
    const noAds = { transactionId: randomUUID(), productId: 'ayurveda.asana.yoga.noads', bundleId: BUNDLE_ID, environment: 'Sandbox' };
    const rNoAds = await api.post('/api/app-store/transactions').send({ signedTransactionInfo: unsignedJWS(noAds) }).expect(200);
    expect(rNoAds.body.granted).toBe(100);

    const advanced = { transactionId: randomUUID(), productId: 'ayurveda.asana.yoga.advanced', bundleId: BUNDLE_ID, environment: 'Sandbox' };
    const rAdv = await api.post('/api/app-store/transactions').send({ signedTransactionInfo: unsignedJWS(advanced) }).expect(200);
    expect(rAdv.body.granted).toBe(250);

    // An unknown product without credits is accepted and grants nothing.
    const unknown = { transactionId: randomUUID(), productId: 'ayurveda.asana.yoga.unknown', bundleId: BUNDLE_ID, environment: 'Sandbox' };
    const r = await api.post('/api/app-store/transactions').send({ signedTransactionInfo: unsignedJWS(unknown) }).expect(200);
    expect(r.body.granted).toBe(0);
  });

  it('drips yearly subscription credits monthly instead of all at once', async () => {
    const { token, body } = await register(app);
    const api = authed(app, token);
    const now = Date.now();
    const oneYearMs = 365 * 24 * 60 * 60 * 1000;
    const txId = randomUUID();
    const yearlyTx = {
      transactionId: txId,
      originalTransactionId: txId,
      productId: 'ayurveda.asana.yoga.premium.yearly',
      bundleId: BUNDLE_ID,
      appAccountToken: body.appAccountToken,
      environment: 'Sandbox',
      purchaseDate: now,
      expiresDate: now + oneYearMs,
    };
    const res = await api.post('/api/app-store/transactions').send({ signedTransactionInfo: unsignedJWS(yearlyTx) }).expect(200);
    // Only month 1 (500) is granted immediately, not all 6,000.
    expect(res.body.granted).toBe(500);
    expect(res.body.wallet.credits).toBe(500);

    // A backdated yearly purchase from 2.5 months ago unlocks 3 monthly installments (m0, m1, m2).
    const twoHalfMonthsAgo = now - 75 * 24 * 60 * 60 * 1000;
    const txId2 = randomUUID();
    const olderYearlyTx = {
      transactionId: txId2,
      originalTransactionId: txId2,
      productId: 'ayurveda.asana.yoga.noads.yearly',
      bundleId: BUNDLE_ID,
      appAccountToken: body.appAccountToken,
      environment: 'Sandbox',
      purchaseDate: twoHalfMonthsAgo,
      expiresDate: twoHalfMonthsAgo + oneYearMs,
    };
    const res2 = await api.post('/api/app-store/transactions').send({ signedTransactionInfo: unsignedJWS(olderYearlyTx) }).expect(200);
    expect(res2.body.granted).toBe(300);
    expect(res2.body.wallet.credits).toBe(800);
  });
});
