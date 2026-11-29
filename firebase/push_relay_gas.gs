/**
 * trancefer 用 外部プッシュ送信サーバー（Google Apps Script・無料枠対応）
 *
 * 【かんたん自動セットアップ（1回だけ）】
 * 1. 下の SERVICE_ACCOUNT_JSON = null; の null を消して、
 *    FirebaseからダウンロードしたサービスアカウントJSONの中身を丸ごと貼り付けて保存。
 * 2. 上部の関数選択で「autoSetupFromJson」を選び、「実行」を1回クリック。
 *    -> 4つのスクリプトプロパティ（認証キー含む）がすべて自動登録されます。
 * 3. 下の実行ログに表示された「認証キー（PUSH_SECRET）」を控える。
 * 4. 安全のため、SERVICE_ACCOUNT_JSON を再び null に戻して保存。
 * 5. 右上「デプロイ」->「新しいデプロイ」->「ウェブアプリ」
 *    （実行するユーザー: 自分 / アクセスできるユーザー: 全員）でURLを発行。
 * 6. あなたのスマホ1台目で URL と認証キーを入れ「保存して全端末へ自動共有」を押せば、
 *    2台目・3台目・大人数のスマホはアプリを開くだけで自動設定されます。
 */

var SERVICE_ACCOUNT_JSON = null;

function autoSetupFromJson() {
  if (!SERVICE_ACCOUNT_JSON || typeof SERVICE_ACCOUNT_JSON !== 'object') {
    throw new Error('SERVICE_ACCOUNT_JSON に Firebase の JSON 内容をそのまま貼り付けてから実行してください。');
  }
  var projectId = String(SERVICE_ACCOUNT_JSON.project_id || '').trim();
  var clientEmail = String(SERVICE_ACCOUNT_JSON.client_email || '').trim();
  var privateKey = String(SERVICE_ACCOUNT_JSON.private_key || '').trim();

  if (!projectId || !clientEmail || !privateKey) {
    throw new Error('JSON に project_id / client_email / private_key が不足しています。');
  }

  var props = PropertiesService.getScriptProperties();
  var secret = (props.getProperty('PUSH_SECRET') || '').trim();
  if (!secret) {
    secret = 'trf_' + Utilities.getUuid().replace(/-/g, '').slice(0, 20);
  }

  props.setProperties({
    PUSH_SECRET: secret,
    FCM_PROJECT_ID: projectId,
    FCM_CLIENT_EMAIL: clientEmail,
    FCM_PRIVATE_KEY: privateKey
  });

  // OAuth トークン取得の疎通テストも自動実行
  _getFcmAccessToken(props);

  Logger.log('====================================================');
  Logger.log('自動セットアップ完了！Firebase 認証テストも成功しました。');
  Logger.log('アプリへ入力する認証キー（PUSH_SECRET）: ' + secret);
  Logger.log('次の手順: SERVICE_ACCOUNT_JSON を null に戻して保存し、ウェブアプリとしてデプロイしてください。');
  Logger.log('====================================================');
}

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
