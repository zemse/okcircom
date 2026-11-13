pragma circom 2.2.3;

// Bus inputs and outputs of subcomponents and component arrays, assigned whole and field by field,
// and a public bus input of main.
bus Pair() {
    signal a;
    signal b;
}

bus Vec(n) {
    signal v[n];
}

template Swap() {
    Pair input i;
    Pair output o;
    o.a <== i.b;
    o.b <== i.a * i.a;
}

template Sum(n) {
    Vec(n) input x;
    signal output s;
    var acc = 0;
    for (var k = 0; k < n; k++) acc += x.v[k];
    s <== acc;
}

template BusComponents() {
    Pair input p;
    Pair output q[2];
    signal output s;
    component sw[2];
    sw[0] = Swap();
    sw[0].i <== p;
    sw[1] = Swap();
    sw[1].i.a <== sw[0].o.b;
    sw[1].i.b <== sw[0].o.a;
    q[0] <== sw[0].o;
    q[1] <== sw[1].o;
    component sum = Sum(3);
    Vec(3) v;
    v.v[0] <== p.a;
    v.v[1] <== p.b;
    v.v[2] <== q[1].a;
    sum.x <== v;
    s <== sum.s;
}

component main {public [p]} = BusComponents();
