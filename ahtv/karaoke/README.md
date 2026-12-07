# AHtv Karaoke 1.0 — integración candidata (NO desplegar)
Rama aislada de main. No ejecutar schema-candidate.sql en producción hasta validar puente y flujos completos. El ajuste no se ha aplicado a Supabase.
 
## Contrato de integración
- Carpeta real: `Música/Karaoke`, junto a `Música/Malucas`. El catálogo deriva catalog_kind de file_path. No modificar el comportamiento de Malucas ni la selección cíclica del repertorio normal.
- El sincronizador archivado v3 usa rglob sobre Música, por lo que descubre la carpeta. Confirmar que sea el sincronizador vigente; revisar paginación del catálogo antes de cualquier sincronización (hay más de 1000 filas).
- Karaoke nunca se fusiona ni se aprueba automáticamente. El usuario debe estar autorizado según las reglas existentes. Máximo 2 activas de ambas modalidades.
- Aprobación administrativa: pending -> authorized, plazo de 60 s del servidor. Confirmación por el propietario exclusivamente: authorized -> accepted. Vencimiento: expired. Cancelación: cancelled. Desaparecen de activas, se conserva registro interno.
- El puente debe llamar periódicamente a ahtv_karaoke_expire (solo servicio); no confiar en la hora del navegador. La consulta v2 del usuario también expira sus solicitudes.
- Cola existente: playing actual no se interrumpe; al terminar, publicidad si corresponde, luego karaoke accepted confirmado por karaoke_confirmed_at asc/id, luego solicitudes musicales por orden actual, luego repertorio normal.
- Nunca seleccionar archivos Karaoke en rotación aleatoria/cíclica. Confirmar ruta local válida y existencia antes de tomar solicitud.
- Tomar solicitud atómicamente (PATCH con filtro id y status=accepted, Prefer return=representation; no iniciar si no devuelve fila); al tomarla se considera iniciada la intro y deja de ser cancelable.
- La intro dura 5 segundos; mostrar artista, título y username_snapshot (nickname, no datos personales). Preparar URL a intro.html con fragmento codificado singer,title,artist y un identificador único para reactivar animación/sonido. No usar texto sin escapar. La página usa el logo existente LogoPrincipal.png y un efecto sintetizado original; comprobar salida de audio en OBS, política de reproducción automática y mezcla.
- Ocultar low third y QR/clave durante intro y karaoke; restaurar estado anterior al terminar, inclusive al fallar. Mantener fuente multimedia nativa y ajustes de sincronización de V8.4.4. No asumir escenas/fuentes que no existan.
- Una interpretación completada suma una canción al contador general; la intro no cuenta. Publicidad conserva prioridad absoluta, incluso entre dos karaokes consecutivos.
- Deshabilitar karaoke impide nuevas solicitudes; no cancelar silenciosamente las existentes.
- No mostrar al cliente el aviso de prioridad ni cuenta regresiva en administración. Mantener pendientes y cola en tarjetas existentes.
 
## Antes de desplegar
1. Obtener AHtv_Puente.py y Lua NowPlaying vigentes del iMac, sin secretos ni archivo de configuración. No reinstalar V8, V8.3 o V8.4.3.
2. Adaptar puente, verificar reglas de rotación y sincronización; preparar respaldo y rollback.
3. Probar SQL en entorno aislado, incluidos permisos de propietario/admin, límite de 2, carrera confirmación/vencimiento y cancelación/toma, no fusión, modo automático y notificaciones. Comprobar vencimientos sin cliente conectado.
4. Prueba de dos karaokes y publicidad, audio de intro, restauración de overlays, fallo de archivo, reinicio y retorno normal. Verificar que música, Malucas y goteo no cambien.
5. Aplicar esquema coordinadamente con puente/UI en ventana de mantenimiento. Mantener karaoke_enabled=false hasta validar. No fusionar esta rama por separado.
 
Estado: cambios web/SQL e intro candidatos; sintaxis JavaScript comprobada, pruebas de ejecución y puente pendientes. No se modificó main, Supabase ni OBS.
