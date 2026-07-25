package Market::Replay;

# =============================================================================
# Market::Replay
# Responsabilidad: orquestar el modo Replay (Inicio/Play/Pause/Step
# Forward/Step Backward/Fast Forward/Exit) sobre un Market::MarketData.
#
# =============================================================================

use strict;
use warnings;

sub new {
    my ($class, %args) = @_;
    my $self = {
        market     => $args{market},
        indicators => $args{indicators},
        schedule   => $args{schedule},    # sub($delay_ms, $cb)
        on_change  => $args{on_change},   # sub() -> notifica a la UI 
        on_error   => $args{on_error},    # sub($label, $err) -> opcional
        on_busy    => $args{on_busy},     

        play_interval_ms  => $args{play_interval_ms}  // 200,
        fast_forward_step => $args{fast_forward_step} // 5,

        rebuild_chunk_size => $args{rebuild_chunk_size} // 1500,

        checkpoint_safety_margin => $args{checkpoint_safety_margin} // 250,

        _active  => 0,
        _playing => 0,
        _fast    => 0,
        _busy    => 0,     # hay una reconstruccion async en curso
        _ts      => undef,

        _live_snapshot => undef,  # foto del estado
    };
    bless $self, $class;
    return $self;
}

# -----------------------------------------------------------------------------
# Consultas de estado (para que la UI sincronice botones/labels)
# -----------------------------------------------------------------------------
sub is_active  { return $_[0]->{_active}  ? 1 : 0; }
sub is_playing { return $_[0]->{_playing} ? 1 : 0; }
sub is_fast    { return $_[0]->{_fast}    ? 1 : 0; }
sub is_busy    { return $_[0]->{_busy}    ? 1 : 0; }
sub current_ts { return $_[0]->{_ts}; }

# -----------------------------------------------------------------------------
# _safe($label, $cb)  (privado)
# Ejecuta $cb protegido con eval. Si falla, avisa por warn y por
# on_error (si existe) en vez de tirar abajo el programa, y devuelve
# undef. Toda operacion que toque indicadores/market pasa por aqui.
# -----------------------------------------------------------------------------
sub _safe {
    my ($self, $label, $cb) = @_;
    my $result;
    my $ok = eval { $result = $cb->(); 1 };
    unless ($ok) {
        my $err = $@ || 'error desconocido';
        warn "[Market::Replay] $label: $err";
        $self->{on_error}->($label, $err) if $self->{on_error};
        return undef;
    }
    return $result;
}

# -----------------------------------------------------------------------------
# start($ts)
# Activa el modo replay con el puntero en el timestamp dado. No necesita
# coincidir exactamente con una vela: la frontera se ancla a la vela mas
# reciente con ts <= $ts (ver _effective_last_index en MarketData).
# -----------------------------------------------------------------------------
sub start {
    my ($self, $ts) = @_;
    return unless defined $ts;
    return if $self->{_busy};

    my $market = $self->{market};
    my $ind    = $self->{indicators};
    return unless $market;

    if ($ind && !$self->{_live_snapshot}) {
        my $snap = $self->_safe('congelar estado en vivo', sub { $ind->snapshot });
        $self->{_live_snapshot} = $snap if $snap;
        # Si $snap no se pudo tomar (indicador no clonable, etc.), no es
        # fatal: exit_replay caera de vuelta al rebuild completo clasico.
    }

    my $gen = ++$self->{_gen};

    $self->{_active}  = 1;
    $self->{_playing} = 0;
    $self->{_fast}    = 0;
    $self->{_busy}    = 1;
    $self->_notify_busy;   # opcional: la UI puede mostrar "cargando..."

    $self->_safe('fijar frontera de replay (start)', sub {
        $market->set_replay_boundary($ts); 1;
    });

    my $target_idx = $self->_safe('leer indice objetivo (start)', sub {
        $market->last_index;
    });
    $target_idx //= -1;

    $self->_rebuild_to_index_async($gen, $target_idx, sub {
        return unless $gen == $self->{_gen};   # superado por una orden mas nueva
        $self->{_ts}   = $market->get_replay_boundary;
        $self->{_busy} = 0;
        $self->_notify_busy;
        $self->_notify;
    });
}

# -----------------------------------------------------------------------------
# step_forward($n)
# Avanza $n velas (default 1) de la temporalidad ACTIVA, una por una,
# alimentando incrementalmente los indicadores. Se detiene sola al
# llegar al final de los datos crudos disponibles 
# -----------------------------------------------------------------------------
sub step_forward {
    my ($self, $n) = @_;
    $n //= 1;
    return unless $self->{_active};
    return if $self->{_busy};

    my $market = $self->{market};
    my $ind    = $self->{indicators};

    my $raw_last = $self->_safe('raw_last_index (step_forward)', sub { $market->raw_last_index });
    my $cur_idx  = $self->_safe('last_index (step_forward)',     sub { $market->last_index });
    return unless defined $raw_last && defined $cur_idx;
    return if $cur_idx >= $raw_last;   # ya estamos al final

    my $target = $cur_idx + $n;
    $target = $raw_last if $target > $raw_last;

    $self->_safe('avanzar velas (step_forward)', sub {
        for my $idx ( ($cur_idx + 1) .. $target ) {
            my $c = $market->raw_get_candle($idx);
            next unless $c;
            $market->set_replay_boundary($c->{ts});
            $ind->update_last($market) if $ind;
        }
        1;
    });

    $self->{_ts} = $market->get_replay_boundary;
    $self->_auto_pause_if_at_end;
    $self->_notify;
}

# -----------------------------------------------------------------------------
# step_backward($n)
# Retrocede $n velas (default 1). Sigue siendo, por politica de diseño,
# un recalculo "desde un punto conocido correcto" 
# -----------------------------------------------------------------------------
sub step_backward {
    my ($self, $n) = @_;
    $n //= 1;
    return unless $self->{_active};
    return if $self->{_busy};

    my $market = $self->{market};
    my $cur_idx = $self->_safe('last_index (step_backward)', sub { $market->last_index });
    return unless defined $cur_idx;
    return if $cur_idx <= 0;   # ya estamos en la primera vela visible

    my $target = $cur_idx - $n;
    $target = 0 if $target < 0;

    my $c = $self->_safe('leer vela objetivo (step_backward)', sub {
        $market->raw_get_candle($target);
    });
    return unless $c;

    my $gen = ++$self->{_gen};
    $self->{_busy} = 1;
    $self->_notify_busy;

    $self->_safe('fijar frontera de replay (step_backward)', sub {
        $market->set_replay_boundary($c->{ts}); 1;
    });

    $self->_rebuild_to_index_async($gen, $target, sub {
        return unless $gen == $self->{_gen};
        $self->{_ts}   = $market->get_replay_boundary;
        $self->{_busy} = 0;
        $self->_notify_busy;
        $self->_notify;
    });
}

# -----------------------------------------------------------------------------
# play / fast_forward / pause
# Play normal SIEMPRE resetea el modo rapido (si se venia de Fast
# Forward y se presiona Play, vuelve a 1x). pause() detiene cualquiera
# de los dos sin distincion.
# -----------------------------------------------------------------------------
sub play {
    my ($self) = @_;
    return unless $self->{_active};
    return if $self->{_busy};
    $self->{_fast} = 0;
    return if $self->{_playing};
    $self->{_playing} = 1;
    $self->_notify;
    $self->_schedule_tick;
}

sub fast_forward {
    my ($self) = @_;
    return unless $self->{_active};
    return if $self->{_busy};
    $self->{_fast} = 1;
    return if $self->{_playing};
    $self->{_playing} = 1;
    $self->_notify;
    $self->_schedule_tick;
}

sub pause {
    my ($self) = @_;
    return unless $self->{_playing};
    $self->{_playing} = 0;
    $self->_notify;
}

# -----------------------------------------------------------------------------
# _schedule_tick (privado)
# Programa el siguiente paso automatico via el callback "schedule"
# inyectado (en produccion, un wrapper sobre $canvas->after).
# -----------------------------------------------------------------------------
sub _schedule_tick {
    my ($self) = @_;
    return unless $self->{_playing};
    return unless $self->{schedule};

    my $gen = $self->{_gen};

    $self->{schedule}->( $self->{play_interval_ms}, sub {
        return unless $gen == $self->{_gen};   # el replay se reinicio/salio mientras esperabamos
        return unless $self->{_playing};
        my $step_n = $self->{_fast} ? $self->{fast_forward_step} : 1;
        $self->_safe('tick de play/fast-forward', sub { $self->step_forward($step_n); 1 });
        $self->_schedule_tick if $self->{_playing};
    });
}

sub _auto_pause_if_at_end {
    my ($self) = @_;
    my $market = $self->{market};
    my $last   = $self->_safe('last_index (auto-pause)',     sub { $market->last_index });
    my $raw    = $self->_safe('raw_last_index (auto-pause)', sub { $market->raw_last_index });
    if (defined $last && defined $raw && $last >= $raw) {
        $self->{_playing} = 0;
        $self->{_fast}    = 0;
    }
}

# -----------------------------------------------------------------------------
# exit_replay
# Vuelve exactamente al estado "en vivo": limpia la frontera de replay.
# -----------------------------------------------------------------------------
sub exit_replay {
    my ($self) = @_;
    return unless $self->{_active} || $self->{_busy};

    my $gen = ++$self->{_gen};   # invalida cualquier reconstruccion en curso

    $self->{_playing} = 0;
    $self->{_active}  = 0;
    $self->{_fast}    = 0;
    $self->{_ts}       = undef;

    my $market = $self->{market};
    my $ind    = $self->{indicators};

    $self->_safe('limpiar frontera de replay', sub { $market->clear_replay_boundary; 1 });

    if ($ind && $self->{_live_snapshot}) {
        $self->{_busy} = 1;
        $self->_notify_busy;

        $self->_safe('restaurar estado en vivo (exit rapido)', sub {
            $ind->restore($self->{_live_snapshot}, $market); 1;
        });

        $self->{_busy} = 0;
        $self->_notify_busy;
        $self->_notify;
        return;
    }

    # --- Camino de respaldo: sin snapshot disponible ------------------------
    $self->{_busy} = 1;
    $self->_notify_busy;

    $self->_safe('reset_all (exit sin snapshot)', sub { $ind->reset_all; 1 }) if $ind;

    my $target_idx = $self->_safe('size total (exit sin snapshot)', sub {
        $market->size - 1;
    });
    $target_idx //= -1;

    $self->_process_chunk_async($gen, 0, $target_idx, sub {
        return unless $gen == $self->{_gen};
        $self->{_busy} = 0;
        $self->_notify_busy;
        $self->_notify;
    });
}

# -----------------------------------------------------------------------------
# _rebuild_to_index_async($gen, $target_idx, $done_cb)  (privado)
# Reconstruye los indicadores hasta $target_idx (inclusive) partiendo
# del checkpoint disponible mas cercano (con margen de seguridad), o
# desde cero si no hay ninguno util. El tramo restante se procesa en
# bloques no bloqueantes (ver _process_chunk_async). $done_cb se invoca
# al terminar (o de inmediato si no hay nada que hacer).
# -----------------------------------------------------------------------------
sub _rebuild_to_index_async {
    my ($self, $gen, $target_idx, $done_cb) = @_;
    my $market = $self->{market};
    my $ind    = $self->{indicators};

    unless ($ind) {
        $done_cb->();
        return;
    }

    if (!defined $target_idx || $target_idx < 0) {
        $self->_safe('reset_all (frontera vacia)', sub { $ind->reset_all; 1 });
        $done_cb->();
        return;
    }

    my $start_idx = 0;

    if ($ind->can('nearest_checkpoint_at_or_before') && $ind->can('restore')) {
        my $cp = $self->_safe('buscar checkpoint', sub {
            $ind->nearest_checkpoint_at_or_before($target_idx, $self->{checkpoint_safety_margin});
        });

        if ($cp) {
            my $ok = $self->_safe('restaurar checkpoint', sub { $ind->restore($cp->{snap}, $market); 1 });
            if ($ok) {
                $start_idx = $cp->{index} + 1;
            } else {
                # Restaurar fallo: mas vale reconstruir todo que quedar en
                # un estado indefinido.
                $self->_safe('reset_all (fallback tras error de restore)', sub { $ind->reset_all; 1 });
                $start_idx = 0;
            }
        } else {
            $self->_safe('reset_all (sin checkpoint util)', sub { $ind->reset_all; 1 });
            $start_idx = 0;
        }
    } else {
        # IndicatorManager antiguo, sin soporte de checkpoints: se cae de
        # vuelta al comportamiento original, pero igualmente troceado.
        $self->_safe('reset_all (sin soporte de checkpoints)', sub { $ind->reset_all; 1 });
        $start_idx = 0;
    }

    $self->_process_chunk_async($gen, $start_idx, $target_idx, $done_cb);
}

# -----------------------------------------------------------------------------
# _process_chunk_async($gen, $idx, $target_idx, $done_cb)  (privado)
# Reconstruye [$idx..$target_idx] en bloques de $rebuild_chunk_size
# velas, cediendo el control al event loop entre bloque y bloque via el
# callback "schedule" inyectado. Si $gen quedo obsoleto (otra orden
# start/step/exit se disparo mientras tanto), se aborta en silencio: la
# orden mas nueva ya se esta encargando de dejar todo consistente.
# -----------------------------------------------------------------------------
sub _process_chunk_async {
    my ($self, $gen, $idx, $target_idx, $done_cb) = @_;
    return unless $gen == $self->{_gen};

    my $market = $self->{market};
    my $ind    = $self->{indicators};
    my $chunk  = $self->{rebuild_chunk_size};
    $chunk = 1 if !$chunk || $chunk < 1;

    if (!defined $target_idx || $idx > $target_idx) {
        $done_cb->();
        return;
    }

    my $end = $idx + $chunk - 1;
    $end = $target_idx if $end > $target_idx;

    $self->_safe('reconstruir tramo incremental', sub {
        die "IndicatorManager sin soporte de rebuild_range (actualizar "
          . "Market/IndicatorManager.pm junto con este modulo)\n"
            unless $ind->can('rebuild_range');
        $ind->rebuild_range($market, $idx, $end);
        1;
    });

    return unless $gen == $self->{_gen};   # pudo invalidarse durante el trabajo de arriba

    if ($end >= $target_idx) {
        $done_cb->();
        return;
    }

    my $next_idx = $end + 1;
    if ($self->{schedule}) {
        $self->{schedule}->(0, sub {
            $self->_process_chunk_async($gen, $next_idx, $target_idx, $done_cb);
        });
    } else {
        # Sin scheduler disponible (ej. tests headless): continuar en el
        # mismo turno, equivalente en resultado al rebuild_all original.
        $self->_process_chunk_async($gen, $next_idx, $target_idx, $done_cb);
    }
}

sub _notify {
    my ($self) = @_;
    $self->_safe('notificar on_change', sub { $self->{on_change}->(); 1 })
        if $self->{on_change};
}

# -----------------------------------------------------------------------------
# _notify_busy (privado)
# Notificacion SEPARADA de _notify/on_change (que debe conservar el
# mismo timing exacto que en la version original: solo cuando el estado
# ya esta listo.
# -----------------------------------------------------------------------------
sub _notify_busy {
    my ($self) = @_;
    $self->_safe('notificar on_busy', sub { $self->{on_busy}->($self->is_busy); 1 })
        if $self->{on_busy};
}

1;