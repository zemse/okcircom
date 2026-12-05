pragma circom 2.2.0;

// Inline arrays of buses: own buses, bus fields, bus arrays of arrays, nested literals, partial and field
// targets, inline switch elements, component inputs and outputs, anonymous components and equalities.
bus Q() { signal z[2]; }
bus P() { signal x; Q() q; }
bus R() { Q() q[2]; signal y; }

template Pair() {
    input P() p[2];
    output P() o[2];
    o <== [p[1], p[0]];
}

template Sum() {
    input P() p[2];
    output P() o;
    o.x <== p[0].x * p[1].x;
    o.q <== p[1].q;
}

template Main(k) {
    input P() a;
    input P() b;
    input P() c[2];
    input Q() d;
    signal input w;
    output P() own[2];
    output P() rows[2][2];
    output P() nested[2][2];
    output P() part[2][2];
    output Q() fields[2];
    output R() r;
    output P() switched[2];
    output P() swapped[2];
    output P() summed;
    output P() anonymous;
    output P() witness[2];

    own <== [a, b];
    rows <== [c, [b, a]];
    nested <== [[a, b], [c[0], c[1]]];
    part[0] <== [b, b];
    part[1] <== [c[1], a];
    fields <== [a.q, d];
    r.q <== [d, b.q];
    r.y <== w;
    switched <== [k == 0 ? a : b, k == 1 ? a : b];

    component pair = Pair();
    pair.p <== [a, c[0]];
    swapped <== [pair.o[1], pair.o[0]];
    own === [a, b];
    [b, a] === [own[1], own[0]];

    component sum = Sum();
    sum.p <== [a, b];
    summed <== sum.o;
    anonymous <== Sum()([c[1], b]);

    witness <-- [b, a];
    witness[0].x === b.x;
}

component main = Main(1);
