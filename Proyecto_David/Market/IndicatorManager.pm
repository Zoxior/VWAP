package Market::IndicatorManager;

# =============================================================================
# Market::IndicatorManager
# Responsabilidad: gestionar indicadores tecnicos desacoplados del render.
# Permite registrar, recalcular y consultar valores de indicadores.
#
# Cada indicador registrado debe implementar:
#   - update_last($market_data)       (streaming)
#   - update_at_index($md, $idx)      (rebuild)
#   - get_values()  -> arrayref
#   - reset()
# =============================================================================

use strict;
use warnings;
use Storable     qw(dclone);
use Scalar::Util qw(blessed refaddr);

sub new {
    my ($class) = @_;
    bless {
        indicators   => {},
        _order       => [],   # orden de registro (iteracion determinista)
        _checkpoints => [],   # [ { index => $i, snap => $snapshot }, ... ] ascendente
    }, $class;
}

# -----------------------------------------------------------------------------
# register
# Registra un indicador bajo un nombre clave (ej: 'atr').
# -----------------------------------------------------------------------------
sub register {
    my ($self, $name, $indicator) = @_;
    $self->{indicators}{$name} = $indicator;
    push @{ $self->{_order} }, $name
        unless grep { $_ eq $name } @{ $self->{_order} };
}

# -----------------------------------------------------------------------------
# update_last
# Notifica a cada indicador que llego una nueva vela (la ultima).
# Uso: streaming en tiempo real.
# -----------------------------------------------------------------------------
sub update_last {
    my ($self, $market_data) = @_;
    for my $name (@{ $self->{_order} }) {
        $self->{indicators}{$name}->update_last($market_data);
    }
}

# -----------------------------------------------------------------------------
# rebuild_range
# Recalcula todos los indicadores para el tramo de indices [$from..$to]
# (ambos inclusive), en orden ascendente, respetando el orden de registro
# en cada vela (igual que rebuild_all, del que es la version generalizada).
# NO llama a reset(): quien invoque esto es responsable de partir de un
# estado coherente (reset_all, o un restore() de checkpoint previo).
# -----------------------------------------------------------------------------
sub rebuild_range {
    my ($self, $market_data, $from, $to) = @_;
    return if $to < $from;
    for my $i ($from .. $to) {
        for my $name (@{ $self->{_order} }) {
            my $ind = $self->{indicators}{$name};
            $ind->update_at_index($market_data, $i) if $ind->can('update_at_index');
        }
    }
}

# -----------------------------------------------------------------------------
# rebuild_all
# Recalcula todos los indicadores desde cero recorriendo todos los indices.
# Uso: inicializacion del programa o cambio de timeframe.
# -----------------------------------------------------------------------------
sub rebuild_all {
    my ($self, $market_data) = @_;
    my $size = $market_data->size;
    return if $size <= 0;
    $self->rebuild_range($market_data, 0, $size - 1);
}

# -----------------------------------------------------------------------------
# rebuild_all_with_checkpoints
# Igual que rebuild_all, pero en el MISMO recorrido va tomando "fotos"
# (snapshot()) del estado de todos los indicadores cada $interval velas.
# Esas fotos permiten a Market::Replay saltar a cualquier punto del
# historial sin recalcular desde el indice 0 cada vez: solo hace falta
# restaurar el checkpoint mas cercano <= al indice buscado y recalcular,
# de forma incremental, el pequeño tramo restante.
#
# Pensado para llamarse UNA vez, al arrancar la aplicacion, en lugar de
# rebuild_all (no duplica trabajo: es exactamente el mismo recorrido,
# solo que ademas persiste snapshots periodicos).
#
# %opts:
#   interval => N   (default 500) velas entre checkpoints.
# -----------------------------------------------------------------------------
sub rebuild_all_with_checkpoints {
    my ($self, $market_data, %opts) = @_;
    my $interval = $opts{interval} // 500;
    $interval = 1 if $interval < 1;

    $self->{_checkpoints} = [];
    my $size = $market_data->size;
    return if $size <= 0;

    my $idx = 0;
    while ($idx < $size) {
        my $end = $idx + $interval - 1;
        $end = $size - 1 if $end > $size - 1;

        $self->rebuild_range($market_data, $idx, $end);

        my $snap = eval { $self->snapshot };
        if ($snap) {
            push @{ $self->{_checkpoints} }, { index => $end, snap => $snap };
        } else {
            warn "[Market::IndicatorManager] no se pudo tomar snapshot en indice $end: $@";
        }

        $idx = $end + 1;
    }
}

# -----------------------------------------------------------------------------
# nearest_checkpoint_at_or_before($idx, $margin)
# Devuelve el checkpoint (hashref {index,snap}) mas cercano cuyo indice
# cumple  checkpoint.index <= ($idx - $margin), o undef si no existe
# ninguno (dataset sin checkpoints, o $idx demasiado temprano).
#
# -----------------------------------------------------------------------------
sub nearest_checkpoint_at_or_before {
    my ($self, $idx, $margin) = @_;
    $margin //= 0;
    my $cps = $self->{_checkpoints};
    return undef unless $cps && @$cps;

    my $limit = $idx - $margin;
    return undef if $limit < $cps->[0]{index};

    my ($lo, $hi, $found) = (0, $#$cps, undef);
    while ($lo <= $hi) {
        my $mid = int( ($lo + $hi) / 2 );
        if ( $cps->[$mid]{index} <= $limit ) {
            $found = $cps->[$mid];
            $lo    = $mid + 1;
        } else {
            $hi = $mid - 1;
        }
    }
    return $found;
}

sub has_checkpoints {
    my ($self) = @_;
    return scalar @{ $self->{_checkpoints} // [] };
}

# -----------------------------------------------------------------------------
# snapshot
# Clona en UNA sola pasada (Storable::dclone) el hash completo de
# indicadores registrados. Al ser una unica llamada de dclone sobre todo
# el grafo, las referencias COMPARTIDAS entre indicadores
# -----------------------------------------------------------------------------
sub snapshot {
    my ($self) = @_;
    return dclone($self->{indicators});
}

# -----------------------------------------------------------------------------
# restore($snap, @keep_live)
# Restaura el estado de todos los indicadores a partir de un snapshot
# previo. Clona el snapshot de nuevo en cada restauracion (nunca se
# reutilizan las mismas estructuras entre restores, para que un restore
# posterior no pueda "contaminar" uno anterior via referencias
# compartidas).
#
# @keep_live: objetos EXTERNOS (no registrados como indicadores, p.ej.
# Market::MarketData) que algun indicador pueda guardar como referencia
# interna (ej. TrendLineChannel guarda $market para el modo auto). Sin
# esto, esas referencias quedarian sobreescritas por la copia CONGELADA
# que trajo el snapshot (dclone clona TODO lo alcanzable, incluido
# $market si un indicador lo referencia), y el indicador terminaria
# leyendo datos de mercado estancados en el momento del checkpoint en
# vez de la instancia viva que se sigue actualizando -- causa tipica de
# que un calculo "en vivo" dentro de un indicador (ej. un canal auto)
# deje de progresar vela a vela y en su lugar salte de golpe al proximo
# recalculo completo.
# -----------------------------------------------------------------------------
sub restore {
    my ($self, $snap, @keep_live) = @_;
    return unless $snap;

    my $fresh = dclone($snap);

    my %live_addr;
    for my $name (@{ $self->{_order} }) {
        my $obj = $self->{indicators}{$name};
        $live_addr{ refaddr($obj) } = 1 if ref($obj);
    }
    for my $obj (@keep_live) {
        $live_addr{ refaddr($obj) } = 1 if ref($obj);
    }

    for my $name (@{ $self->{_order} }) {
        next unless exists $fresh->{$name};
        my $live_ind  = $self->{indicators}{$name};
        my $clone_ind = $fresh->{$name};
        next unless ref($live_ind) && ref($clone_ind);
        next unless ref($live_ind) eq ref($clone_ind);

        my %keep_refs;
        for my $k (keys %$live_ind) {
            my $v = $live_ind->{$k};
            next unless ref($v) && blessed($v);
            $keep_refs{$k} = $v if $live_addr{ refaddr($v) };
        }

        %$live_ind = %$clone_ind;
        $live_ind->{$_} = $keep_refs{$_} for keys %keep_refs;
    }
}

# -----------------------------------------------------------------------------
# get
# Devuelve el arrayref de valores de un indicador (paralelo a las velas).
# -----------------------------------------------------------------------------
sub get {
    my ($self, $name) = @_;
    return undef unless exists $self->{indicators}{$name};
    return $self->{indicators}{$name}->get_values;
}

# -----------------------------------------------------------------------------
# slice_array
# Devuelve los valores del indicador para el rango [start..end].
# Los undef se preservan (velas sin valor calculado, p.ej. seed del ATR).
# -----------------------------------------------------------------------------
sub slice_array {
    my ($self, $name, $start, $end) = @_;
    my $vals = $self->get($name);
    return [] unless defined $vals && @$vals;

    my $last = $#$vals;
    $start = 0     if $start < 0;
    $end   = $last if $end > $last;
    return [] if $start > $end;

    return [ @{$vals}[$start .. $end] ];
}

# -----------------------------------------------------------------------------
# reset_all
# Reinicia todos los indicadores (necesario al cambiar timeframe).
# -----------------------------------------------------------------------------
sub reset_all {
    my ($self) = @_;
    for my $name (@{ $self->{_order} }) {
        $self->{indicators}{$name}->reset;
    }
}

1;