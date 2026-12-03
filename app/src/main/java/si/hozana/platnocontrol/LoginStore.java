package si.hozana.platnocontrol;

import android.content.SharedPreferences;
import android.security.keystore.KeyGenParameterSpec;
import android.security.keystore.KeyProperties;
import android.util.Base64;
import android.util.Log;

import java.nio.charset.StandardCharsets;
import java.security.KeyStore;

import javax.crypto.Cipher;
import javax.crypto.KeyGenerator;
import javax.crypto.SecretKey;
import javax.crypto.spec.GCMParameterSpec;

/**
 * Keeps the remote site's login (email + password) in SharedPreferences.
 * The password is encrypted with an AES key that lives in the Android Keystore,
 * so it never sits in the prefs file in plain text.
 */
final class LoginStore {

    private static final String TAG = "PlatnoControl";
    private static final String KEYSTORE = "AndroidKeyStore";
    private static final String KEY_ALIAS = "platno_login";
    private static final String TRANSFORMATION = "AES/GCM/NoPadding";
    private static final String KEY_EMAIL = "login_email";
    private static final String KEY_PASSWORD = "login_password";
    private static final String KEY_IV = "login_iv";

    /** Saved login; both fields are non-empty. */
    static final class Login {
        final String email;
        final String password;

        Login(String email, String password) {
            this.email = email;
            this.password = password;
        }
    }

    private final SharedPreferences prefs;

    LoginStore(SharedPreferences prefs) {
        this.prefs = prefs;
    }

    boolean has() {
        return prefs.contains(KEY_EMAIL) && prefs.contains(KEY_PASSWORD);
    }

    /** Returns the saved login, or null if there is none or it cannot be decrypted. */
    Login load() {
        String email = prefs.getString(KEY_EMAIL, null);
        String enc = prefs.getString(KEY_PASSWORD, null);
        String iv = prefs.getString(KEY_IV, null);
        if (email == null || enc == null || iv == null) {
            return null;
        }
        try {
            Cipher c = Cipher.getInstance(TRANSFORMATION);
            c.init(Cipher.DECRYPT_MODE, key(), new GCMParameterSpec(128, Base64.decode(iv, Base64.NO_WRAP)));
            String password = new String(c.doFinal(Base64.decode(enc, Base64.NO_WRAP)), StandardCharsets.UTF_8);
            return new Login(email, password);
        } catch (Exception e) {
            Log.w(TAG, "Saved login unreadable, discarding", e);
            clear();
            return null;
        }
    }

    void save(String email, String password) {
        try {
            Cipher c = Cipher.getInstance(TRANSFORMATION);
            c.init(Cipher.ENCRYPT_MODE, key());
            byte[] enc = c.doFinal(password.getBytes(StandardCharsets.UTF_8));
            prefs.edit()
                    .putString(KEY_EMAIL, email)
                    .putString(KEY_PASSWORD, Base64.encodeToString(enc, Base64.NO_WRAP))
                    .putString(KEY_IV, Base64.encodeToString(c.getIV(), Base64.NO_WRAP))
                    .apply();
        } catch (Exception e) {
            Log.e(TAG, "Cannot save login", e);
        }
    }

    void clear() {
        prefs.edit().remove(KEY_EMAIL).remove(KEY_PASSWORD).remove(KEY_IV).apply();
    }

    private static SecretKey key() throws Exception {
        KeyStore ks = KeyStore.getInstance(KEYSTORE);
        ks.load(null);
        if (ks.containsAlias(KEY_ALIAS)) {
            return ((KeyStore.SecretKeyEntry) ks.getEntry(KEY_ALIAS, null)).getSecretKey();
        }
        KeyGenerator kg = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, KEYSTORE);
        kg.init(new KeyGenParameterSpec.Builder(KEY_ALIAS,
                KeyProperties.PURPOSE_ENCRYPT | KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256)
                .build());
        return kg.generateKey();
    }
}
