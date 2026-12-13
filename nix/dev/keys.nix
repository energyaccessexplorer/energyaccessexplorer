# Fixed development JWT credentials shared by the local services.
{ pkgs }:

{
  keys = {
    devJwkPrivate = pkgs.writeText "ea-private.jwk" ''
      {
        "kty": "RSA",
        "n": "wjsNP2immAGmo-7MV5dXrIGuB3x7jHyNiiEaqZvIvPmNYSI-kOnIQAFhZEKAlDQHyVBlAadQNr4rjgetTBY8yO6crwuGsGf8bKbCF8lnoe1jXh6w8boS4kLriWGvq6YmI0NpamhZ5D7MPozPN0RUeYEoOZq-L_n1LbuM3Yi4XunQxIB5uXszmuJAOMZmvhWREckPRKANIivS-As7ea8OzS00xPvrz7Bd-tom4bkdqCzuzty1dYxkv67uA_i1AMMFc4x0mioJ6O9FBdIZyOJdg-OydoNjVrCM3HQr-eRhpZGkBoXVj8xIVZXhhNHubbRT2wu8yx3G8yDbqlxZG1lBkQ",
        "e": "AQAB",
        "d": "JHmI8xmwwVZ8CAiR_Lf52bYvq427uOXyAZjWZDgSYjSeEXnoFHgmqChqNPUNJue_d5V-pmkYdfNQBBfaejGp4BT5PSEVvd6FR5UoWWWz7bOCB9yNH5PxNGbbSx0aa4pj2pbv_rDSgrutSOjSCB-vmnLADlNKOIHBAoHYQgkJEJ-VsCMgOlJwk4-rbPIy_GRCQIZqAaWiHc_z23vOLQehdIMnHmQ_sR35kNRG9BjqfSd_Kui_xCUHSQDrbXjsgL744wNPykhbreleLbIkC2Zs_Fb1hhBIlTkTjVTwYRCrHTUX685-v_nIuzoK6rrhHHyrn0KaMhbLzXNAyf1fozhibQ",
        "p": "7VrmaRxCyWyhDdFdYwHICW_EjN1AHFfM0gyy1HekgJy45mjXwKSZliIGJEkTn3JD6cQ4L0Sn7O2y0V-NEKJvlwritp_E2a-ch8dpUePybp2X_UCmCr9Vqk1FLiS7VueZldabbnM_FD21vJXSP2NrE2FYCL9mHoBR_5yiTOpVSYU",
        "q": "0Xzwop2csoE-mi6B1iTE_vSme_GjvtwE5Cc42s8lVN1ZD0E2V29igIEmrUTedD2ItJ4Qg0f1pU49MD53_OHsHyHeaJLPReHdj8GlHRU4ulCisGOtVbsiWm5EPYTuTAMfNyFcr6TzpzxOvSXVcii_iHU0T18SRgT38kzX3jhI750",
        "dp": "uyed3uulzeWV6KtZk6Pn82jp9pjO4IpquoXAzL-6Op9ZPHUXCpO_dx5E8X-dtXAIFN_f3YWpU6zp_yX0uVUb4GF4-r9oHK3YI0gdx7CRjJ8_JTZAtuC_z5U2I3hbL99Wv0uFK8Y7yt4N2zHXopvl5lYvcFZbU1mjToZXg4aS0XE",
        "dq": "rJw16sfThYHZA1GuybQiXbFYPGguc-T2YseuoRxtti9sYpVpIUI194xzQfGtGjpZmfljwchZL4v3_vh6BXRiCoTtrVzKTNp-pST516zUwTAP3SdEe49mDv0sXURa1Wb9IX_rzw4rdXDLsC6sYRQSPW3VXFEJzYfqhUur0v6tmkE",
        "qi": "3tv5ZrjQc50x4lfyIqQpehtrO1IWQtIryZbv80Gb1eRb11zz_gr8zvi6sgwUeCD7648jEl4ke3CJ7Pjm5YCGbjLQsi041g2OQ_4JsFlTYj7tqxnO2fTmzD7MNN7w97afHPnatEc0bhynj9jW373aJCT5lXpPXMdUC1ge2wiogPg",
        "alg": "RS256"
      }
    '';

    devJwkPublic = pkgs.writeText "ea.jwk" ''
      {"kty":"RSA","n":"wjsNP2immAGmo-7MV5dXrIGuB3x7jHyNiiEaqZvIvPmNYSI-kOnIQAFhZEKAlDQHyVBlAadQNr4rjgetTBY8yO6crwuGsGf8bKbCF8lnoe1jXh6w8boS4kLriWGvq6YmI0NpamhZ5D7MPozPN0RUeYEoOZq-L_n1LbuM3Yi4XunQxIB5uXszmuJAOMZmvhWREckPRKANIivS-As7ea8OzS00xPvrz7Bd-tom4bkdqCzuzty1dYxkv67uA_i1AMMFc4x0mioJ6O9FBdIZyOJdg-OydoNjVrCM3HQr-eRhpZGkBoXVj8xIVZXhhNHubbRT2wu8yx3G8yDbqlxZG1lBkQ","e":"AQAB"}
    '';

    devPubkeyPem = pkgs.writeText "ea-public.pem" ''
      -----BEGIN PUBLIC KEY-----
      MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAwjsNP2immAGmo+7MV5dX
      rIGuB3x7jHyNiiEaqZvIvPmNYSI+kOnIQAFhZEKAlDQHyVBlAadQNr4rjgetTBY8
      yO6crwuGsGf8bKbCF8lnoe1jXh6w8boS4kLriWGvq6YmI0NpamhZ5D7MPozPN0RU
      eYEoOZq+L/n1LbuM3Yi4XunQxIB5uXszmuJAOMZmvhWREckPRKANIivS+As7ea8O
      zS00xPvrz7Bd+tom4bkdqCzuzty1dYxkv67uA/i1AMMFc4x0mioJ6O9FBdIZyOJd
      g+OydoNjVrCM3HQr+eRhpZGkBoXVj8xIVZXhhNHubbRT2wu8yx3G8yDbqlxZG1lB
      kQIDAQAB
      -----END PUBLIC KEY-----
    '';

    # sign-jwt.js <private-jwk> <role> [kid]: a ten-year RS256 API key.
    signJwt = pkgs.writeText "sign-jwt.js" (builtins.readFile ../supabase/sign-jwt.js);
  };
}
