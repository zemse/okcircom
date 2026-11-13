pragma circom 2.2.3;

// Buses carrying run-time computed values: bus arrays, a bus input fed field by field in reverse,
// a tagged bus output and a bus equality that fails at run time for some inputs.
bus Pair() {
    signal a;
    signal b;
}

template Swap() {
    input Pair() p;
    output Pair() q;
    q.a <-- p.b;
    q.b <-- p.a;
    q.a * 1 === p.b;
}

template Chain(n) {
    input Pair() start;
    output Pair() out[n];
    component s[n];
    for (var i = 0; i < n; i++) {
        s[i] = Swap();
        if (i == 0) {
            s[i].p.b <== start.b;
            s[i].p.a <== start.a;
        } else {
            s[i].p <== s[i - 1].q;
        }
        out[i] <== s[i].q;
    }
}

template BusRuntime() {
    signal input x;
    signal input y;
    output Pair() res[3];
    component c = Chain(3);
    c.start.a <-- x * x;
    c.start.b <-- y \ 2;
    res <== c.out;
    Pair() expect;
    expect.a <-- y \ 2;
    expect.b <-- x * x;
    expect === res[2];
}

component main = BusRuntime();
