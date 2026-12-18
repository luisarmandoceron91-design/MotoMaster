# Mercado Pago Colombia: operación segura

Moto Master usa Checkout Pro con moneda `COP`. La aplicación Flutter nunca recibe ni guarda Access Tokens, secretos OAuth ni datos de tarjeta. El precio se vuelve a consultar en PostgreSQL, la orden queda `awaiting_payment` y solo el webhook, validado y contrastado con la API de Mercado Pago, puede marcarla como aprobada.

## Antes de desplegar

1. En Mercado Pago Developers crea/configura una aplicación para Colombia y registra exactamente esta URL OAuth: `https://jisfsfgbyvzjvyohqbuv.supabase.co/functions/v1/mercadopago-oauth-callback`.
2. Registra el webhook HTTPS: `https://jisfsfgbyvzjvyohqbuv.supabase.co/functions/v1/mercadopago-webhook`, tópico `payment`, y copia su firma secreta.
3. Configura **solamente en Supabase Edge Function Secrets**, nunca en Flutter, Git ni Render:

```text
MP_TEST_CLIENT_ID=
MP_TEST_CLIENT_SECRET=
MP_PROD_CLIENT_ID=
MP_PROD_CLIENT_SECRET=
MP_OAUTH_REDIRECT_URI=https://jisfsfgbyvzjvyohqbuv.supabase.co/functions/v1/mercadopago-oauth-callback
MP_WEBHOOK_SECRET=
MP_TOKEN_ENCRYPTION_KEY=<32 bytes aleatorios codificados en base64>
APP_URL=https://motomaster-avance-1.onrender.com
MP_PRODUCTION_ENABLED=false
```

4. Aplica la migración, despliega las cuatro funciones y vincula desde la configuración de cada taller su cuenta de Mercado Pago de **prueba**. OAuth mantiene una cuenta por taller; no se crea ninguna preferencia usando una cuenta central.

## Pruebas obligatorias

- Mantén `MP_PRODUCTION_ENABLED=false`.
- Prueba Checkout Pro en incógnito con cuenta compradora de prueba y las tarjetas de prueba oficiales. Verifica `approved`, `rejected` y `pending` (PSE/medios offline terminan inicialmente pendientes).
- Revisa en `payment_webhook_events` que los webhooks repetidos no dupliquen la operación y que la orden solo pase a `paid` después de que la función consulte Mercado Pago.
- Comprueba retorno `success`, `pending` y `failure`, notificaciones de cliente/taller e historial de órdenes.

## Producción

No activar `MP_PRODUCTION_ENABLED=true` hasta tener autorización expresa, cuentas de talleres verificadas y pruebas aprobadas. Mercado Pago determina los medios disponibles (tarjetas, débito, PSE y otros) según país, cuenta y operación; Moto Master no los fuerza ni captura datos de tarjeta.

Fuentes oficiales: [crear una preferencia](https://www.mercadopago.com.co/developers/es/reference/online-payments/checkout-pro-preferences/create-preference/post), [webhooks de Checkout Pro](https://www.mercadopago.com.co/developers/es/docs/checkout-pro-orders/notifications?scope=prod), [OAuth](https://www.mercadopago.com.co/developers/es/docs/security/oauth/creation) y [compras de prueba](https://www.mercadopago.com.co/developers/es/docs/checkout-pro-preferences/integration-test/test-purchases).
