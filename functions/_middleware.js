export async function onRequest(context) {
  const url = new URL(context.request.url);
  if (url.hostname === 'riversofchile.pages.dev') {
    url.protocol = 'https:';
    url.hostname = 'www.riversofchile.com';
    url.port = '';
    return Response.redirect(url.toString(), 301);
  }
  return context.next();
}
