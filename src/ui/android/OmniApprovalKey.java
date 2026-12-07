// src/ui/android/OmniApprovalKey.java
package com.omni;

import android.app.Activity;
import android.content.Context;
import android.content.pm.PackageManager;
import android.hardware.biometrics.BiometricManager;
import android.hardware.biometrics.BiometricPrompt;
import android.os.Build;
import android.os.CancellationSignal;
import android.security.keystore.KeyGenParameterSpec;
import android.security.keystore.KeyPermanentlyInvalidatedException;
import android.security.keystore.KeyProperties;

import java.math.BigInteger;
import java.security.KeyPairGenerator;
import java.security.KeyStore;
import java.security.PrivateKey;
import java.security.ProviderException;
import java.security.Signature;
import java.security.interfaces.ECPublicKey;
import java.security.spec.ECGenParameterSpec;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.Executor;

/// Approval keys: Keystore P-256 keys. Each signature needs the strong biometric.
/// A new enrolment breaks the key. `sign` blocks: not on the main thread.
public final class OmniApprovalKey {
    private static final String PROVIDER = "AndroidKeyStore";
    private static final String PREFIX = "omni.approvalkey.";

    /// The calling thread's last `sign`: 0 signed, 1 cancelled, 2 invalidated,
    /// 3 not found, 4 failed. Per thread, so two signs at once each read their own.
    private static final ThreadLocal<Integer> status = ThreadLocal.withInitial(() -> 0);

    public static int lastStatus() {
        return status.get();
    }

    private OmniApprovalKey() {}

    /// 1 if a strong biometric is usable, else 0.
    @SuppressWarnings("deprecation")
    public static int biometry(Context context) {
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                BiometricManager manager = context.getSystemService(BiometricManager.class);
                return manager != null && manager.canAuthenticate(BiometricManager.Authenticators.BIOMETRIC_STRONG)
                        == BiometricManager.BIOMETRIC_SUCCESS ? 1 : 0;
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                BiometricManager manager = context.getSystemService(BiometricManager.class);
                return manager != null && manager.canAuthenticate() == BiometricManager.BIOMETRIC_SUCCESS ? 1 : 0;
            }
            // API 28: fingerprint only.
            if (!context.getPackageManager().hasSystemFeature(PackageManager.FEATURE_FINGERPRINT)) return 0;
            android.hardware.fingerprint.FingerprintManager fingerprints =
                    context.getSystemService(android.hardware.fingerprint.FingerprintManager.class);
            return fingerprints != null && fingerprints.isHardwareDetected() && fingerprints.hasEnrolledFingerprints() ? 1 : 0;
        } catch (Throwable t) {
            return 0;
        }
    }

    public static boolean has(Context context, String tag) {
        try {
            KeyStore store = KeyStore.getInstance(PROVIDER);
            store.load(null);
            return store.containsAlias(PREFIX + tag);
        } catch (Throwable t) {
            return false;
        }
    }

    /// Replaces any key. Returns the public key, x9.63, or null.
    public static synchronized byte[] create(Context context, String tag) {
        try {
            String alias = PREFIX + tag;
            KeyStore store = KeyStore.getInstance(PROVIDER);
            store.load(null);
            if (store.containsAlias(alias)) store.deleteEntry(alias);

            KeyGenParameterSpec.Builder spec = new KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_SIGN)
                    .setAlgorithmParameterSpec(new ECGenParameterSpec("secp256r1"))
                    .setDigests(KeyProperties.DIGEST_SHA256)
                    .setUserAuthenticationRequired(true)
                    .setInvalidatedByBiometricEnrollment(true);
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                // Every use. Strong biometric only.
                spec.setUserAuthenticationParameters(0, KeyProperties.AUTH_BIOMETRIC_STRONG);
            }
            KeyPairGenerator generator = KeyPairGenerator.getInstance(KeyProperties.KEY_ALGORITHM_EC, PROVIDER);
            // StrongBox where the phone has one, as the device key: a separate secure chip, not
            // only the TEE. Else the TEE, as before.
            boolean strongBox = context.getPackageManager().hasSystemFeature(PackageManager.FEATURE_STRONGBOX_KEYSTORE);
            if (strongBox) {
                try {
                    spec.setIsStrongBoxBacked(true);
                    generator.initialize(spec.build());
                    generator.generateKeyPair();
                } catch (ProviderException e) {
                    // StrongBoxUnavailableException, named by its parent as the device key does.
                    spec.setIsStrongBoxBacked(false);
                    generator.initialize(spec.build());
                    generator.generateKeyPair();
                }
            } else {
                generator.initialize(spec.build());
                generator.generateKeyPair();
            }

            ECPublicKey key = (ECPublicKey) store.getCertificate(alias).getPublicKey();
            byte[] out = new byte[65];
            out[0] = 0x04;
            put(key.getW().getAffineX(), out, 1);
            put(key.getW().getAffineY(), out, 33);
            return out;
        } catch (Throwable t) {
            return null;
        }
    }

    private static void put(BigInteger coordinate, byte[] out, int offset) {
        byte[] bytes = coordinate.toByteArray();
        int length = Math.min(bytes.length, 32);
        System.arraycopy(bytes, bytes.length - length, out, offset + 32 - length, length);
    }

    /// Prompts, then signs: SHA256withECDSA, DER. Null on failure; see `lastStatus()`.
    public static byte[] sign(final Activity activity, String tag, final byte[] message,
                              final String title, final String reason, final String cancel) {
        final Signature signature;
        try {
            KeyStore store = KeyStore.getInstance(PROVIDER);
            store.load(null);
            KeyStore.Entry entry = store.getEntry(PREFIX + tag, null);
            if (!(entry instanceof KeyStore.PrivateKeyEntry)) { status.set(3); return null; }
            PrivateKey key = ((KeyStore.PrivateKeyEntry) entry).getPrivateKey();
            signature = Signature.getInstance("SHA256withECDSA");
            signature.initSign(key);
        } catch (KeyPermanentlyInvalidatedException e) {
            status.set(2);
            return null;
        } catch (Throwable t) {
            status.set(4);
            return null;
        }

        final CountDownLatch done = new CountDownLatch(1);
        final byte[][] result = new byte[1][];
        final int[] ended = {4};
        final Executor main = activity.getMainExecutor();
        activity.runOnUiThread(() -> {
            try {
                BiometricPrompt.Builder builder = new BiometricPrompt.Builder(activity)
                        .setTitle(title)
                        .setNegativeButton(cancel, main, (dialog, which) -> { ended[0] = 1; done.countDown(); });
                if (reason != null && !reason.isEmpty()) builder.setSubtitle(reason);
                BiometricPrompt prompt = builder.build();
                prompt.authenticate(new BiometricPrompt.CryptoObject(signature), new CancellationSignal(), main,
                        new BiometricPrompt.AuthenticationCallback() {
                            @Override
                            public void onAuthenticationSucceeded(BiometricPrompt.AuthenticationResult outcome) {
                                try {
                                    Signature unlocked = outcome.getCryptoObject().getSignature();
                                    unlocked.update(message);
                                    result[0] = unlocked.sign();
                                    ended[0] = 0;
                                } catch (Throwable t) {
                                    ended[0] = 4;
                                }
                                done.countDown();
                            }

                            @Override
                            public void onAuthenticationError(int code, CharSequence text) {
                                // The cancel button uses the listener above.
                                boolean cancelled = code == BiometricPrompt.BIOMETRIC_ERROR_USER_CANCELED
                                        || code == BiometricPrompt.BIOMETRIC_ERROR_CANCELED;
                                ended[0] = cancelled ? 1 : 4;
                                done.countDown();
                            }
                            // onAuthenticationFailed: not recognised. The prompt stays.
                        });
            } catch (Throwable t) {
                ended[0] = 4;
                done.countDown();
            }
        });
        try {
            done.await();
        } catch (InterruptedException e) {
            ended[0] = 1;
        }
        status.set(ended[0]);
        return result[0];
    }

    public static synchronized boolean delete(Context context, String tag) {
        try {
            KeyStore store = KeyStore.getInstance(PROVIDER);
            store.load(null);
            String alias = PREFIX + tag;
            if (!store.containsAlias(alias)) return false;
            store.deleteEntry(alias);
            return true;
        } catch (Throwable t) {
            return false;
        }
    }
}
