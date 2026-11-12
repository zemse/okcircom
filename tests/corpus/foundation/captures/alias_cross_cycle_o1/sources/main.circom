pragma circom 2.2.3;

// O1 adversarial: a diamond and a cycle of aliases through sibling subcomponents (Fan's two outputs
// rejoin in Join, whose === closes the cycle), and two public inputs equated through a subcomponent,
// one of them also feeding a public output, so a cluster holds three protected signals.
template Fan() {
    signal input i;
    signal output o1;
    signal output o2;
    o1 <== i;
    o2 <== i;
}

template Join() {
    signal input a;
    signal input b;
    signal output o;
    a === b;
    o <== a;
}

template Diamond() {
    signal input p1;
    signal input p2;
    signal input q;
    signal output x;
    signal output y;
    signal output w;
    component f = Fan();
    f.i <== q;
    component j = Join();
    j.a <== f.o1;
    j.b <== f.o2;
    x <== j.o;
    component g = Fan();
    g.i <== p2;
    p1 === g.o1;
    y <== g.o2;
    w <== x * y;
}

component main {public [p1, p2]} = Diamond();
