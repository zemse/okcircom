pragma circom 2.2.3;

template AliasGraph() {
    signal input x;
    signal input y;
    signal output pub_a;
    signal output pub_b;
    signal output pub_c;
    signal output sq;
    signal output scaled_out;
    // Chain.
    signal c0;
    signal c1;
    signal c2;
    signal c3;
    c0 <== x;
    c1 <== c0;
    c2 <== c1;
    c3 <== c2;
    // Diamond.
    signal d_left;
    signal d_right;
    signal d_join;
    d_left <== y;
    d_right <== y;
    d_join <== d_left;
    d_join === d_right;
    // Cycle.
    signal r0;
    signal r1;
    signal r2;
    r0 <== c3;
    r1 <== r0;
    r2 <== r1;
    r2 === r0;
    // Scaled equality and a non-alias multiple.
    signal sc;
    signal dbl;
    sc <-- x;
    2 * sc === 2 * x;
    dbl <== 2 * y;
    // Protected outputs joined to the same clusters.
    pub_a <== c3;
    pub_b <== r2;
    pub_c <== d_join;
    sq <== r2 * d_join;
    scaled_out <== sc * dbl;
}

component main = AliasGraph();
