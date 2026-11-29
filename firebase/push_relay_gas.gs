/**
 * trancefer 用 外部プッシュ送信サーバー（Google Apps Script・無料枠対応）
 */
function doPost(e) {
  try {
    var props = PropertiesService.getScriptProperties();
    var expectedSecret = (props.getProperty('PUSH_SECRET') || '').trim();
    var body = JSON.parse((e && e.postData && e.postData.contents) || '{}');
    if (expectedSecret && body.secret !== expectedSecret) {
      return _json({ ok: false, error: 'unauthorized' });
    }

    var tokens = Array.isArray(body.tokens) ? body.tokens : [];
    var data = body.data || {};
    var stringData = {};
    Object.keys(data).forEach(function (k) {
      stringData[k] = String(data[k]);
    });

    var projectId = (props.getProperty('FCM_PROJECT_ID') || '').trim();
    var accessToken = _getFcmAccessToken(props);
    var url = 'https://fcm.googleapis.com/v1/projects/' + projectId + '/messages:send';
    var sent = 0;
    var errors = [];

    tokens.forEach(function (tok) {
      if (!tok) return;
      var payload = {
        message: {
          token: String(tok),
          data: stringData,
          android: {
            priority: 'HIGH',
            ttl: '45s'
          }
        }
      };
      var res = UrlFetchApp.fetch(url, {
        method: 'post',
        contentType: 'application/json',
        headers: { Authorization: 'Bearer ' + accessToken },
        payload: JSON.stringify(payload),
        muteHttpExceptions: true
      });
      if (res.getResponseCode() >= 200 && res.getResponseCode() < 300) {
        sent++;
      } else {
        errors.push(res.getResponseCode() + ':' + res.getContentText());
      }
    });

    return _json({ ok: true, sent: sent, errors: errors });
  } catch (err) {
    return _json({ ok: false, error: String(err) });
  }
}

function _getFcmAccessToken(props) {
  var email = (props.getProperty('FCM_CLIENT_EMAIL') || '').trim();
  var key = (props.getProperty('FCM_PRIVATE_KEY') || '').replace(/\\n/g, '\n');
  var now = Math.floor(Date.now() / 1000);
  var header = _b64url(JSON.stringify({ alg: 'RS256', typ: 'JWT' }));
  var claim = _b64url(JSON.stringify({
    iss: email,
    scope: 'https://www.googleapis.com/auth/firebase.messaging',
    aud: 'https://oauth2.googleapis.com/token',
    iat: now,
    exp: now + 3600
  }));
  var sigBytes = Utilities.computeRsaSha256Signature(header + '.' + claim, key);
  var jwt = header + '.' + claim + '.' + _b64urlBytes(sigBytes);

  var res = UrlFetchApp.fetch('https://oauth2.googleapis.com/token', {
    method: 'post',
    payload: {
      grant_type: 'urn:ietf:params:oauth:grant-type:jwt-bearer',
      assertion: jwt
    },
    muteHttpExceptions: true
  });
  var json = JSON.parse(res.getContentText());
  if (!json.access_token) {
    throw new Error('OAuth error: ' + res.getContentText());
  }
  return json.access_token;
}

function _b64url(str) {
  return _b64urlBytes(Utilities.newBlob(str).getBytes());
}

function _b64urlBytes(bytes) {
  return Utilities.base64EncodeWebSafe(bytes).replace(/=+$/, '');
}

function _json(obj) {
  return ContentService.createTextOutput(JSON.stringify(obj))
    .setMimeType(ContentService.MimeType.JSON);
}
