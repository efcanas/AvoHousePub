# Actualizaciones del puente AHtv

Usar `versiones_puente.actualizar(transformar, validar)` en las próximas actualizaciones del puente del iMac. Para instaladores de un solo archivo, incorporar la rutina al compilar el instalador. Mantener el puente en uso y su respaldo inmediatamente anterior. Durante la actualización se conserva también la copia de la versión que se reemplaza.

La prueba `validar()` debe comprobar el funcionamiento de la nueva versión después del reinicio. Usar evidencia posterior a la actualización, por ejemplo la confirmación de sincronización del nuevo proceso y una prueba específica del cambio. Retornar `True` únicamente al superar las comprobaciones. Solo entonces retirar la copia más antigua. Si falla, restaurar la versión que funcionaba y conservar su respaldo. Incluir el recuento final y copiar el resultado de Terminal al portapapeles.
